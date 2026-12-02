#import <AppKit/AppKit.h>
#import <AudioUnit/AudioUnit.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMIDI/CoreMIDI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "engine.hpp"
#include "manifest.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <climits>
#include <memory>
#include <stdexcept>

using namespace qo;
static NSString* testStateDirectory = nil;
static bool previewMode = false;
static NSString* str(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()] ?: @""; }
static NSString* stringValue(id v, NSString* fallback = @"") { return [v isKindOfClass:NSString.class] ? v : fallback; }
static NSDictionary* dictionaryValue(id v) { return [v isKindOfClass:NSDictionary.class] ? v : @{}; }
static NSArray* arrayValue(id v) { return [v isKindOfClass:NSArray.class] ? v : @[]; }
static double numeric(id v, double fallback) { return [v isKindOfClass:NSNumber.class] && std::isfinite([v doubleValue]) ? [v doubleValue] : fallback; }
static NSTextField* label(NSString* title, NSRect frame, CGFloat size = 15) {
    NSTextField* v = [NSTextField labelWithString:title]; v.frame = frame; v.font = [NSFont systemFontOfSize:size]; return v;
}
static NSButton* button(NSString* title, NSRect frame, id target, SEL action) {
    NSButton* b = [NSButton buttonWithTitle:title target:target action:action]; b.frame = frame; b.bezelStyle = NSBezelStyleRounded; return b;
}
@interface StopButton : NSButton
@end
@implementation StopButton
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL enabled = self.state == NSControlStateValueOn;
    NSBezierPath* shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,1,1) xRadius:9 yRadius:9];
    [(enabled ? NSColor.controlAccentColor : NSColor.controlBackgroundColor) setFill]; [shape fill];
    [NSColor.separatorColor setStroke]; [shape stroke];
    NSImage* graphic = enabled && self.alternateImage ? self.alternateImage : self.image;
    NSRect titleRect = NSInsetRect(self.bounds,14,0);
    if (graphic) {
        [graphic drawInRect:NSMakeRect(10,8,48,48) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        titleRect.origin.x += 54; titleRect.size.width -= 54;
    }
    NSMutableParagraphStyle* paragraph = [[NSMutableParagraphStyle alloc] init]; paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary* attributes = @{NSFontAttributeName:self.font, NSForegroundColorAttributeName:enabled ? NSColor.whiteColor : NSColor.labelColor,
        NSParagraphStyleAttributeName:paragraph};
    NSString* title = [NSString stringWithFormat:@"%@ %@",enabled ? @"●" : @"○",self.title];
    CGFloat height = [title sizeWithAttributes:attributes].height;
    titleRect.origin.y = (self.bounds.size.height-height)/2; titleRect.size.height = height;
    [title drawInRect:titleRect withAttributes:attributes];
}
@end
static bool property(AudioObjectID id, AudioObjectPropertySelector selector, void* value, UInt32 size,
                     AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(id, &address, 0, nullptr, &size, value) == noErr;
}
static NSString* deviceString(AudioObjectID id, AudioObjectPropertySelector selector) {
    CFStringRef value = nullptr;
    if (!property(id, selector, &value, sizeof(value)) || !value) return @"";
    return CFBridgingRelease(value);
}
static std::vector<OutputDevice> outputDevices() {
    AudioObjectPropertyAddress address{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr, &bytes) != noErr) return {};
    std::vector<AudioDeviceID> ids(bytes / sizeof(AudioDeviceID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &bytes, ids.data()) != noErr) return {};
    std::vector<OutputDevice> devices;
    for (auto id : ids) {
        AudioObjectPropertyAddress streams{kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
        UInt32 count = 0;
        if (AudioObjectGetPropertyDataSize(id, &streams, 0, nullptr, &count) != noErr || count == 0) continue;
        UInt32 alive = 0, transport = 0; Float64 rate = 48000;
        property(id, kAudioDevicePropertyDeviceIsAlive, &alive, sizeof(alive));
        property(id, kAudioDevicePropertyTransportType, &transport, sizeof(transport));
        property(id, kAudioDevicePropertyNominalSampleRate, &rate, sizeof(rate));
        devices.push_back({id, [deviceString(id, kAudioDevicePropertyDeviceUID) UTF8String],
                           transport == kAudioDeviceTransportTypeBuiltIn, bool(alive), rate});
    }
    return devices;
}
struct AudioBridge { Engine* engine = nullptr; std::atomic<uint64_t> callbacks{0}; };
struct MidiBridge {
    Engine* engine = nullptr;
    EventQueue<512> learning;
    std::atomic<bool> accepting{false}, learn{false}, dirty{true};
};
struct MidiSource { MidiBridge* bridge; int32_t uid; MidiParser parser; };
static OSStatus audioRender(void* context, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32,
                            UInt32 frames, AudioBufferList* buffers) {
    auto* bridge = static_cast<AudioBridge*>(context);
    if (buffers && buffers->mNumberBuffers == 2 && buffers->mBuffers[0].mData && buffers->mBuffers[1].mData &&
        buffers->mBuffers[0].mDataByteSize >= frames * sizeof(float) && buffers->mBuffers[1].mDataByteSize >= frames * sizeof(float)) {
        bridge->engine->render(static_cast<float*>(buffers->mBuffers[0].mData), static_cast<float*>(buffers->mBuffers[1].mData), frames);
    } else if (buffers) for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i)
        if (buffers->mBuffers[i].mData) std::memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
    bridge->callbacks.fetch_add(1, std::memory_order_relaxed);
    return noErr;
}
static void midiRead(const MIDIPacketList* packets, void*, void* connection) {
    auto* source = static_cast<MidiSource*>(connection); if (!source) return;
    auto* bridge = source->bridge;
    const MIDIPacket* packet = &packets->packet[0];
    for (UInt32 i = 0; i < packets->numPackets; ++i) {
        source->parser.feed(packet->data, packet->length, [&](uint8_t status, uint8_t a, uint8_t b) {
            Event event; event.type = EventType::Midi; event.source = source->uid; event.status = status; event.a = a; event.b = b;
            if (bridge->learn.load(std::memory_order_relaxed)) bridge->learning.push(event);
            else if (bridge->accepting.load(std::memory_order_relaxed)) bridge->engine->push(event);
        });
        packet = MIDIPacketNext(packet);
    }
}
static void midiNotify(const MIDINotification*, void* context) { static_cast<MidiBridge*>(context)->dirty.store(true); }

@interface OrganApp : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    std::unique_ptr<Engine> _engine;
    std::unique_ptr<Organ> _organ;
    Configuration _configuration;
    AudioBridge _audio;
    MidiBridge _midi;
    std::vector<std::unique_ptr<MidiSource>> _sources;
    MIDIClientRef _client;
    MIDIPortRef _port;
    AudioUnit _unit;
    AudioDeviceID _device;
    double _rate;
    uint64_t _lastCallbacks;
    unsigned _stalled;
    NSTimeInterval _preferredRetryAfter;
    bool _sleeping, _loading, _graphics;
    std::array<uint64_t, 2> _stops;
    float _master;
    float _savedExpression;
    bool _restoreExpression;
    NSString* _preferredUID;
    NSString* _organPath;
    NSString* _settingsPath;
    NSString* _lastError;
    NSMutableDictionary* _organStates;
    NSMutableArray* _library;
    NSWindow* _window;
    NSWindow* _advanced;
    NSTextField* _title;
    NSTextField* _status;
    NSTextField* _learnStatus;
    NSTextField* _diagnostics;
    NSScrollView* _scroll;
    NSMutableArray<NSButton*>* _stopButtons;
    NSPopUpButton* _organPicker;
    NSPopUpButton* _registration;
    NSPopUpButton* _audioPicker;
    NSSlider* _volume;
    NSArray<NSTextField*>* _divisionVolumeLabels;
    NSArray<NSTextField*>* _targetNotes;
    NSButton* _login;
    NSButton* _computerKeys;
    NSPopUpButton* _computerDivision;
    NSPopUpButton* _computerOctave;
    id _keyMonitor;
    NSSlider* _expressionSlider;
    NSTextField* _expressionLabel;
    std::array<int,128> _pressedKeys;
    NSInteger _computerDivisionIndex, _computerOctaveIndex;
    bool _computerEnabled;
    Calibration _calibration;
    NSInteger _learningRoute;
}
- (void)loadOrgan:(NSString*)path;
- (void)save;
- (void)stopAudio;
- (void)tick:(id)sender;
@end

@implementation OrganApp
- (instancetype)init {
    if ((self = [super init])) {
        _engine = std::make_unique<Engine>(); _audio.engine = _engine.get(); _midi.engine = _engine.get();
        _pressedKeys.fill(0); _computerEnabled = false; _computerOctaveIndex = 1;
        _master = .12; _savedExpression = 1; _restoreExpression = true; _stops = {5, 0}; _learningRoute = -1;
        _configuration.routes[0] = {0, 0, 36, 96, 36, 0, true};
        _configuration.routes[1] = {0, 1, 36, 96, 36, 1, true};
        _configuration.routes[2] = {0, 2, 36, 67, 36, 2, true};
        _organStates = [NSMutableDictionary dictionary]; _library = [NSMutableArray array];
        _preferredUID = @""; _organPath = @"";
        NSString* directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/QuietOrgan"];
        if (testStateDirectory) directory = testStateDirectory;
        _settingsPath = [directory stringByAppendingPathComponent:@"settings.json"];
    }
    return self;
}
- (void)alert:(NSString*)message {
    NSAlert* alert = [[NSAlert alloc] init]; alert.messageText = @"Quiet Organ"; alert.informativeText = message;
    [alert beginSheetModalForWindow:_window completionHandler:nil];
}
- (void)readSettings {
    NSDictionary* root = nil;
    for (NSString* path in @[_settingsPath, [_settingsPath stringByAppendingString:@".backup"]]) {
        NSData* data = [NSData dataWithContentsOfFile:path];
        id value = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil] : nil;
        if ([value isKindOfClass:NSDictionary.class] && numeric(value[@"version"], 0) == 1) { root = value; break; }
    }
    if (!root) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:_settingsPath]) _lastError = @"Settings could not be read; defaults loaded.";
        return;
    }
    _computerEnabled = numeric(root[@"computerKeys"],0) != 0;
    _computerDivisionIndex = std::clamp(int(numeric(root[@"computerDivision"],0)),0,2);
    _computerOctaveIndex = std::clamp(int(numeric(root[@"computerOctave"],1)),0,3);
    _preferredUID = stringValue(root[@"preferredOutputUID"]); _organPath = stringValue(root[@"lastOrganPath"]);
    _master = std::clamp(float(numeric(root[@"master"], .12)), 0.f, 1.f);
    NSArray* divisionVolumes = arrayValue(root[@"divisionVolumes"]);
    for (NSUInteger i = 0; i < std::min(divisionVolumes.count, NSUInteger(3)); ++i)
        _configuration.divisionVolumes[i] = std::clamp(float(numeric(divisionVolumes[i],1)),0.f,1.f);
    _savedExpression = std::clamp(float(numeric(root[@"expressionLevel"], 1)), 0.f, 1.f);
    _graphics = numeric(root[@"showStopGraphics"], 0) != 0;
    _organStates = [dictionaryValue(root[@"organs"]) mutableCopy];
    for (id item in arrayValue(root[@"library"])) {
        NSDictionary* d = dictionaryValue(item);
        if ([stringValue(d[@"path"]) length]) [_library addObject:@{@"path":stringValue(d[@"path"]), @"name":stringValue(d[@"name"], @"Organ")}];
    }
    NSArray* routes = arrayValue(root[@"routes"]);
    for (NSUInteger i = 0; i < std::min(routes.count, NSUInteger(3)); ++i) {
        NSDictionary* r = dictionaryValue(routes[i]);
        double source = numeric(r[@"source"], 0), channel = numeric(r[@"channel"], -1);
        double low = numeric(r[@"low"], -1), high = numeric(r[@"high"], -1), target = numeric(r[@"targetLow"], -1);
        if (source < INT32_MIN || source > INT32_MAX || channel < 0 || channel > 15 || low < 0 || high > 127 ||
            low > high || target < 0 || target + high - low > 127) continue;
        _configuration.routes[i] = {int32_t(source), uint8_t(channel), uint8_t(low), uint8_t(high), uint8_t(target), uint8_t(i), true};
    }
    NSDictionary* ex = dictionaryValue(root[@"expression"]);
    auto source = numeric(ex[@"source"], 0), channel = numeric(ex[@"channel"], -1), controller = numeric(ex[@"controller"], 11);
    if (source >= INT32_MIN && source <= INT32_MAX && channel >= -1 && channel <= 15 && controller >= 0 && controller <= 127)
        _configuration.expression = {int32_t(source), int(channel), uint8_t(controller), -1};
}
- (NSArray*)enabledStopIDs {
    NSMutableArray* ids = [NSMutableArray array];
    if (_organ) for (size_t i = 0; i < _organ->stops.size(); ++i)
        if ((_stops[i / 64] >> (i % 64)) & 1) [ids addObject:str(_organ->stops[i].id)];
    return ids;
}
- (NSMutableDictionary*)currentState {
    NSString* key = _organ ? str(_organ->id) : @"";
    NSMutableDictionary* state = [dictionaryValue(_organStates[key]) mutableCopy]; _organStates[key] = state; return state;
}
- (void)storeCurrent {
    if (_organ) [self currentState][@"stops"] = [self enabledStopIDs];
}
- (void)save {
    if (!_restoreExpression) _savedExpression = _engine->expressionLevel();
    [self storeCurrent];
    NSMutableArray* routes = [NSMutableArray array];
    for (size_t i = 0; i < 3; ++i) {
        const auto& r = _configuration.routes[i];
        [routes addObject:@{@"source":@(r.source), @"channel":@(r.channel), @"low":@(r.low), @"high":@(r.high), @"targetLow":@(r.targetLow)}];
    }
    const auto& x = _configuration.expression;
    NSDictionary* root = @{@"computerKeys":@(_computerEnabled), @"computerDivision":@(_computerDivisionIndex), @"computerOctave":@(_computerOctaveIndex), @"version":@1, @"preferredOutputUID":_preferredUID, @"lastOrganPath":_organPath,
        @"master":@(_master), @"divisionVolumes":@[@(_configuration.divisionVolumes[0]),@(_configuration.divisionVolumes[1]),@(_configuration.divisionVolumes[2])],
        @"expressionLevel":@(_savedExpression), @"showStopGraphics":@(_graphics), @"organs":_organStates, @"library":_library, @"routes":routes,
        @"expression":@{@"source":@(x.source), @"channel":@(x.channel), @"controller":@(x.controller)}};
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
    NSFileManager* files = NSFileManager.defaultManager;
    [files createDirectoryAtPath:[_settingsPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:&error];
    NSData* previous = [NSData dataWithContentsOfFile:_settingsPath];
    if (previous && [NSJSONSerialization JSONObjectWithData:previous options:0 error:nil])
        [previous writeToFile:[_settingsPath stringByAppendingString:@".backup"] options:NSDataWritingAtomic error:nil];
    if (!data || ![data writeToFile:_settingsPath options:NSDataWritingAtomic error:&error])
        _lastError = [@"Settings were not saved: " stringByAppendingString:error.localizedDescription ?: @"unknown error"];
}
- (void)applicationDidFinishLaunching:(NSNotification*)notification {
    (void)notification; [self readSettings];
    NSMenu* menu = [[NSMenu alloc] init]; NSMenuItem* appMenuItem = [[NSMenuItem alloc] init]; [menu addItem:appMenuItem];
    NSMenu* appMenu = [[NSMenu alloc] init]; [appMenu addItemWithTitle:@"Quit Quiet Organ" action:@selector(terminate:) keyEquivalent:@"q"];
    appMenuItem.submenu = appMenu; NSApp.mainMenu = menu;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,1000,740)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Quiet Organ"; _window.minSize = NSMakeSize(1000,650); _window.delegate = self;
    if (!previewMode) [_window setFrameAutosaveName:@"QuietOrganMainWindow"];
    if (previewMode || ![_window setFrameUsingName:@"QuietOrganMainWindow"]) [_window center];
    NSView* view = _window.contentView;
    _title = label(@"Quiet Organ", NSMakeRect(28,685,944,30), 25); _title.autoresizingMask = NSViewMinYMargin; [view addSubview:_title];
    _organPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(28,638,350,32)];
    _organPicker.target = self; _organPicker.action = @selector(selectOrgan:); _organPicker.autoresizingMask = NSViewMinYMargin; [view addSubview:_organPicker];
    for (NSButton* b in @[button(@"Open organ…",NSMakeRect(390,638,140,32),self,@selector(openOrgan:)),
                          button(@"Advanced…",NSMakeRect(830,638,140,32),self,@selector(showAdvanced:)),
                          button(@"Silence",NSMakeRect(685,638,130,32),self,@selector(panic:))]) {
        b.autoresizingMask = NSViewMinYMargin; [view addSubview:b];
    }
    _scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20,250,960,368)];
    _scroll.hasVerticalScroller = YES; _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; [view addSubview:_scroll];
    _computerKeys = [NSButton checkboxWithTitle:@"Play with Mac keyboard" target:self action:@selector(computerSettings:)];
    _computerKeys.frame = NSMakeRect(28,188,245,28); _computerKeys.state = _computerEnabled ? NSControlStateValueOn : NSControlStateValueOff; [view addSubview:_computerKeys];
    _computerDivision = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(280,186,180,32)];
    [_computerDivision addItemsWithTitles:@[@"Lower keyboard",@"Upper keyboard",@"Pedals"]]; [_computerDivision selectItemAtIndex:_computerDivisionIndex];
    _computerDivision.target = self; _computerDivision.action = @selector(computerSettings:); [view addSubview:_computerDivision];
    _computerOctave = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(470,186,180,32)];
    [_computerOctave addItemsWithTitles:@[@"C2–C3 (36–48)",@"C3–C4 (48–60)",@"C4–C5 (60–72)",@"C5–C6 (72–84)"]]; [_computerOctave selectItemAtIndex:_computerOctaveIndex];
    _computerOctave.target = self; _computerOctave.action = @selector(computerSettings:); [view addSubview:_computerOctave];
    [view addSubview:label(@"White keys: A S D F G H J K    ·    Black keys: W E T Y U    ·    Select a stop, then hold keys to play.",NSMakeRect(28,220,940,24),13)];
    _expressionLabel = label(@"Expression",NSMakeRect(670,190,120,24),13); [view addSubview:_expressionLabel];
    _expressionSlider = [NSSlider sliderWithValue:_savedExpression minValue:0 maxValue:1 target:self action:@selector(manualExpression:)];
    _expressionSlider.frame = NSMakeRect(790,188,170,28); _expressionSlider.accessibilityLabel = @"Expression level"; [view addSubview:_expressionSlider];
    __weak OrganApp* weakSelf = self;
    _keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp handler:^NSEvent*(NSEvent* event) { return [weakSelf computerEvent:event]; }];
    NSMutableArray* volumeLabels = [NSMutableArray array]; NSArray* divisionNames = @[@"Lower",@"Upper",@"Pedals"];
    for (NSUInteger i = 0; i < 3; ++i) {
        CGFloat x = 28 + i * 314;
        [view addSubview:label(divisionNames[i],NSMakeRect(x,148,75,25))];
        NSSlider* slider = [NSSlider sliderWithValue:_configuration.divisionVolumes[i] minValue:0 maxValue:1 target:self action:@selector(divisionVolume:)];
        slider.frame = NSMakeRect(x+76,147,172,28); slider.tag = NSInteger(i);
        slider.accessibilityLabel = [divisionNames[i] stringByAppendingString:@" volume"];
        [view addSubview:slider];
        NSTextField* percent = label([NSString stringWithFormat:@"%.0f%%",_configuration.divisionVolumes[i]*100],NSMakeRect(x+254,148,55,25),14);
        [view addSubview:percent]; [volumeLabels addObject:percent];
    }
    _divisionVolumeLabels = volumeLabels;
    [view addSubview:label(@"Registration",NSMakeRect(28,96,115,25))];
    _registration = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(145,92,160,32)];
    for (int i = 1; i <= 8; ++i) [_registration addItemWithTitle:[NSString stringWithFormat:@"Memory %d", i]];
    [view addSubview:_registration]; [view addSubview:button(@"Recall",NSMakeRect(315,92,100,32),self,@selector(recall:))];
    [view addSubview:button(@"Save stops",NSMakeRect(420,92,120,32),self,@selector(saveRegistration:))];
    [view addSubview:label(@"Volume",NSMakeRect(595,96,75,25))];
    _volume = [NSSlider sliderWithValue:_master minValue:0 maxValue:1 target:self action:@selector(volume:)];
    _volume.frame = NSMakeRect(680,94,280,28); [view addSubview:_volume];
    _status = label(@"Starting…",NSMakeRect(28,24,940,48),14); _status.maximumNumberOfLines = 2; [view addSubview:_status];
    [self rebuildOrganPicker]; [_window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    if (!previewMode) MIDIClientCreate(CFSTR("Quiet Organ"), midiNotify, &_midi, &_client);
    NSNotificationCenter* workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [workspace addObserver:self selector:@selector(front:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [NSTimer scheduledTimerWithTimeInterval:.05 target:self selector:@selector(learnTick:) userInfo:nil repeats:YES];
    // A transferred folder can supply its organ without machine-specific paths.
    NSString* bundled = [[[NSBundle.mainBundle.bundlePath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Organs/Stiehr-Mockers"] stringByAppendingPathComponent:@"organ.json"];
    if ((!_organPath.length || ![NSFileManager.defaultManager fileExistsAtPath:_organPath]) && [NSFileManager.defaultManager fileExistsAtPath:bundled]) _organPath = bundled;
    [self loadOrgan:_organPath];
}
- (void)rebuildOrganPicker {
    [_organPicker removeAllItems]; [_organPicker addItemWithTitle:@"Practice organ (generated)"]; _organPicker.lastItem.representedObject = @"";
    for (NSDictionary* entry in _library) { [_organPicker addItemWithTitle:entry[@"name"]]; _organPicker.lastItem.representedObject = entry[@"path"]; }
    for (NSMenuItem* item in _organPicker.itemArray) if ([item.representedObject isEqual:_organPath]) [_organPicker selectItem:item];
}
- (void)selectOrgan:(id)sender { (void)sender; if (!_loading) [self loadOrgan:_organPicker.selectedItem.representedObject]; }
- (void)openOrgan:(id)sender {
    (void)sender; if (_loading) return;
    NSOpenPanel* panel = NSOpenPanel.openPanel; panel.allowedContentTypes = @[UTTypeJSON]; panel.message = @"Choose a Quiet Organ manifest. Raw Hauptwerk / GrandOrgue definitions are not supported by this prototype.";
    [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse result) { if (result == NSModalResponseOK) [self loadOrgan:panel.URL.path]; }];
}
- (void)loadOrgan:(NSString*)path {
    if (_loading) return;
    [self save]; [self stopAudio]; _midi.learn.store(false); _learningRoute = -1;
    _loading = true; _status.stringValue = @"Loading samples…"; _organPicker.enabled = NO;
    _organ.reset(); // Unload before loading another large organ: bounded peak sample RAM.
    NSString* requestedPath = [path copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        Organ* loaded = nullptr; NSString* failure = nil;
        try { loaded = requestedPath.length ? loadManifest(requestedPath.UTF8String).release() : new Organ(makeDemoOrgan()); }
        catch (const std::exception& e) { failure = str(e.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_loading = false; self->_organPicker.enabled = YES;
            if (!loaded) {
                self->_organ = std::make_unique<Organ>(makeDemoOrgan()); self->_organPath = @"";
                [self alert:[@"The organ could not be loaded. The practice organ is available.\n\n" stringByAppendingString:failure ?: @"Unknown error"]];
            } else { self->_organ.reset(loaded); self->_organPath = requestedPath; }
            if (loaded && requestedPath.length) {
                NSIndexSet* existing = [self->_library indexesOfObjectsPassingTest:^BOOL(NSDictionary* item, NSUInteger index, BOOL* stop) {
                    (void)index; (void)stop; return [item[@"path"] isEqual:requestedPath];
                }];
                [self->_library removeObjectsAtIndexes:existing];
                [self->_library addObject:@{@"path":requestedPath, @"name":str(self->_organ->name)}];
            }
            NSDictionary* state = dictionaryValue(self->_organStates[str(self->_organ->id)]);
            if (state[@"stops"]) [self setStopsFromIDs:arrayValue(state[@"stops"])];
            else self->_stops = self->_organPath.length ? std::array<uint64_t,2>{0,0} : std::array<uint64_t,2>{5,0};
            self->_title.stringValue = str(self->_organ->name); [self rebuildStops]; [self rebuildOrganPicker];
            self->_midi.dirty.store(true); [self save]; [self tick:nil];
        });
    });
}
- (void)setStopsFromIDs:(NSArray*)ids {
    _stops = {0,0};
    if (_organ) for (size_t i = 0; i < _organ->stops.size(); ++i)
        if ([ids containsObject:str(_organ->stops[i].id)]) _stops[i/64] |= uint64_t(1) << (i%64);
}
- (void)rebuildStops {
    if (!_organ) return;
    _stopButtons = [NSMutableArray array];
    std::array<size_t,3> counts{};
    for (const auto& stop : _organ->stops) if (stop.division < 3) ++counts[stop.division];
    size_t contentHeight = 20;
    for (auto count : counts) contentHeight += 42 + ((count+2)/3)*76;
    CGFloat height = std::max(CGFloat(430), CGFloat(contentHeight));
    NSView* document = [[NSView alloc] initWithFrame:NSMakeRect(0,0,930,height)];
    CGFloat y = height - 40; NSArray* names = @[@"Lower keyboard", @"Upper keyboard", @"Pedals · “Lower:” buttons add lower-keyboard sounds"];
    for (int d = 0; d < 3; ++d) {
        [document addSubview:label(names[d],NSMakeRect(12,y,850,28),19)]; size_t index = 0;
        for (size_t s = 0; s < _organ->stops.size(); ++s) {
            const auto& stop = _organ->stops[s]; if (stop.division != d) continue;
            NSButton* b = [[StopButton alloc] initWithFrame:NSMakeRect(12 + (index%3) * 302,y-70-(index/3)*76,288,64)];
            b.title = str(stop.name); b.toolTip = str(stop.name); b.target = self; b.action = @selector(toggleStop:);
            b.buttonType = NSButtonTypePushOnPushOff; b.bezelStyle = NSBezelStyleRegularSquare;
            b.font = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium]; b.tag = NSInteger(s);
            b.state = ((_stops[s/64] >> (s%64)) & 1) ? NSControlStateValueOn : NSControlStateValueOff;
            if (_graphics && !stop.imageOff.empty()) { b.image = [[NSImage alloc] initWithContentsOfFile:str(stop.imageOff)]; b.imagePosition = NSImageLeft; b.imageScaling = NSImageScaleProportionallyDown; }
            if (_graphics && !stop.imageOn.empty()) b.alternateImage = [[NSImage alloc] initWithContentsOfFile:str(stop.imageOn)];
            [document addSubview:b]; [_stopButtons addObject:b];
            ++index;
        }
        y -= 42 + ((counts[d]+2)/3)*76;
    }
    _scroll.documentView = document; [document scrollPoint:NSMakePoint(0,std::max(CGFloat(0),height-_scroll.contentSize.height))];
}
- (void)sendStops { Event e; e.type = EventType::Stops; e.stops = _stops; _engine->push(e); }
- (void)toggleStop:(NSButton*)sender { if (!_organ || _loading) return; size_t i = size_t(sender.tag); _stops[i/64] ^= uint64_t(1) << (i%64); [self sendStops]; [self save]; }
- (void)volume:(NSSlider*)sender { _master = sender.floatValue; Event e; e.type = EventType::Master; e.value = _master; _engine->push(e); [self save]; }
- (void)divisionVolume:(NSSlider*)sender {
    size_t division = size_t(sender.tag); if (division >= 3) return;
    _configuration.divisionVolumes[division] = sender.floatValue;
    _divisionVolumeLabels[division].stringValue = [NSString stringWithFormat:@"%.0f%%",sender.floatValue*100];
    Event e; e.type = EventType::DivisionVolume; e.a = uint8_t(division); e.value = sender.floatValue;
    _engine->push(e); [self save];
}
- (void)manualExpression:(NSSlider*)sender {
    _savedExpression = sender.floatValue; Event e; e.type = EventType::Expression; e.value = _savedExpression; _engine->push(e); [self save];
}
- (void)clearComputerKeys {
    for (size_t code = 0; code < _pressedKeys.size(); ++code) if (_pressedKeys[code]) {
        int encoded = _pressedKeys[code] - 1;
        Event e; e.type = EventType::ComputerKey; e.a = encoded % 128; e.b = encoded / 128; e.value = 0; _engine->push(e); _pressedKeys[code] = 0;
    }
}
- (void)computerSettings:(id)sender {
    (void)sender; [self clearComputerKeys];
    _computerEnabled = _computerKeys.state == NSControlStateValueOn;
    _computerDivisionIndex = _computerDivision.indexOfSelectedItem; _computerOctaveIndex = _computerOctave.indexOfSelectedItem; [self save];
}
- (NSEvent*)computerEvent:(NSEvent*)event {
    unsigned code = event.keyCode;
    if (code >= _pressedKeys.size()) return event;
    if (event.type == NSEventTypeKeyUp && _pressedKeys[code]) {
        int encoded = _pressedKeys[code]-1; _pressedKeys[code] = 0;
        Event e; e.type = EventType::ComputerKey; e.a = encoded % 128; e.b = encoded / 128; _engine->push(e); return nil;
    }
    if (!_computerEnabled || _loading || _sleeping || !_window.keyWindow || _window.attachedSheet || event.type != NSEventTypeKeyDown) return event;
    if (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) return event;
    if ([_window.firstResponder isKindOfClass:NSTextView.class]) return event;
    NSString* chars = event.charactersIgnoringModifiers.lowercaseString;
    if (chars.length != 1) return event;
    NSRange index = [@"awsedftgyhujk" rangeOfString:chars]; if (index.location == NSNotFound) return event;
    if (event.isARepeat || _pressedKeys[code]) return nil;
    int note = 36 + int(_computerOctaveIndex)*12 + int(index.location);
    _pressedKeys[code] = 1 + note + int(_computerDivisionIndex)*128;
    Event e; e.type = EventType::ComputerKey; e.a = note; e.b = uint8_t(_computerDivisionIndex); e.value = 1; _engine->push(e); return nil;
}
- (void)windowDidResignKey:(NSNotification*)notification { if (notification.object == _window) [self clearComputerKeys]; }
- (void)applicationDidResignActive:(NSNotification*)notification { (void)notification; [self clearComputerKeys]; }
- (void)panic:(id)sender { (void)sender; [self clearComputerKeys]; _engine->push(Event{}); }
- (void)saveRegistration:(id)sender {
    (void)sender; if (!_organ) return;
    NSMutableDictionary* state = [self currentState]; NSMutableDictionary* memories = [dictionaryValue(state[@"registrations"]) mutableCopy];
    memories[[NSString stringWithFormat:@"%ld", (long)_registration.indexOfSelectedItem]] = [self enabledStopIDs];
    state[@"registrations"] = memories; [self save];
}
- (void)recall:(id)sender {
    (void)sender; if (!_organ) return;
    id ids = dictionaryValue([self currentState][@"registrations"])[[NSString stringWithFormat:@"%ld", (long)_registration.indexOfSelectedItem]];
    if (![ids isKindOfClass:NSArray.class]) { [self alert:@"This memory is empty. Choose stops and click Save stops first."]; return; }
    [self setStopsFromIDs:ids]; [self sendStops]; [self rebuildStops]; [self save];
}
- (void)stopAudio {
    [self clearComputerKeys];
    _midi.accepting.store(false);
    if (_unit) { AudioOutputUnitStop(_unit); AudioUnitUninitialize(_unit); AudioComponentInstanceDispose(_unit); _unit = nullptr; }
    _device = 0; _stalled = 0;
}
- (BOOL)startOutput:(const OutputDevice&)device {
    [self stopAudio];
    if (!_organ) return NO;
    try {
        _engine->configure(_organ.get(), _configuration, device.rate, _stops, _master);
        if (_restoreExpression) { Event ex; ex.type = EventType::Expression; ex.value = _savedExpression; _engine->push(ex); }
        auto check = [](OSStatus result) { if (result != noErr) throw std::runtime_error("Core Audio error " + std::to_string(result)); };
        AudioComponentDescription desc{kAudioUnitType_Output,kAudioUnitSubType_HALOutput,kAudioUnitManufacturer_Apple,0,0};
        AudioComponent component = AudioComponentFindNext(nullptr,&desc); if (!component) throw std::runtime_error("No HAL output unit");
        check(AudioComponentInstanceNew(component,&_unit));
        AudioDeviceID id = device.handle;
        check(AudioUnitSetProperty(_unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&id,sizeof(id)));
        AudioStreamBasicDescription format{}; format.mSampleRate = device.rate; format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
        format.mBytesPerPacket = format.mBytesPerFrame = sizeof(float); format.mFramesPerPacket = 1; format.mChannelsPerFrame = 2; format.mBitsPerChannel = 32;
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,sizeof(format)));
        UInt32 maximum = 4096;
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&maximum,sizeof(maximum)));
        AURenderCallbackStruct callback{audioRender,&_audio};
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&callback,sizeof(callback)));
        check(AudioUnitInitialize(_unit)); check(AudioOutputUnitStart(_unit));
        _device = id; _rate = device.rate; _lastCallbacks = _audio.callbacks.load(); _restoreExpression = false; _midi.accepting.store(true); return YES;
    } catch (const std::exception& e) { _lastError = str(e.what()); [self stopAudio]; return NO; }
}
- (void)reconnectMidi {
    _midi.accepting.store(false);
    if (_port) { MIDIPortDispose(_port); _port = 0; }
    _sources.clear(); _engine->push(Event{});
    if (!_client || MIDIInputPortCreate(_client,CFSTR("Organ input"),midiRead,nullptr,&_port) != noErr) { _lastError = @"Cannot create MIDI input."; return; }
    for (ItemCount i = 0; i < MIDIGetNumberOfSources(); ++i) {
        MIDIEndpointRef endpoint = MIDIGetSource(i); SInt32 uid = 0;
        if (MIDIObjectGetIntegerProperty(endpoint,kMIDIPropertyUniqueID,&uid) != noErr || uid == 0) continue;
        auto source = std::make_unique<MidiSource>(); source->bridge = &_midi; source->uid = uid;
        if (MIDIPortConnectSource(_port,endpoint,source.get()) == noErr) _sources.push_back(std::move(source));
    }
    _midi.accepting.store(_unit && !_sleeping && !_loading);
}
- (void)tick:(id)sender {
    (void)sender; if (_sleeping || _loading || !_organ) return;
    if (previewMode) { _status.stringValue = @"Preview · MIDI and audio hardware disabled"; return; }
    float expression = _engine->expressionLevel();
    _expressionSlider.floatValue = expression;
    _expressionLabel.stringValue = [NSString stringWithFormat:@"Expression %.0f%%",expression*100];
    if (!_restoreExpression && expression != _savedExpression) { _savedExpression = expression; [self save]; }
    if (_midi.dirty.exchange(false)) [self reconnectMidi];
    auto devices = outputDevices();
    auto now = NSDate.timeIntervalSinceReferenceDate;
    auto selected = chooseOutput(devices, now < _preferredRetryAfter ? "" : _preferredUID.UTF8String);
    const OutputDevice* chosen = nullptr; for (const auto& d : devices) if (d.handle == selected) chosen = &d;
    uint64_t callbacks = _audio.callbacks.load();
    if (_unit && callbacks == _lastCallbacks) ++_stalled; else _stalled = 0; _lastCallbacks = callbacks;
    if (!chosen) { [self stopAudio]; _status.stringValue = @"Waiting for an audio output…"; return; }
    if (!_unit || _device != selected || _rate != chosen->rate || _stalled >= 3) {
        bool stalledPreferred = _stalled >= 3 && _preferredUID.length > 0 && chosen->uid == _preferredUID.UTF8String;
        BOOL started = stalledPreferred ? NO : [self startOutput:*chosen];
        if (!started && chosen->uid == _preferredUID.UTF8String) {
            _preferredRetryAfter = now + 5;
            uint32_t fallback = chooseOutput(devices, "");
            for (const auto& d : devices) if (d.handle == fallback && d.handle != chosen->handle) {
                [self startOutput:d]; chosen = &d; break;
            }
        }
    }
    NSString* name = deviceString(_device,kAudioObjectPropertyName);
    BOOL fallback = _preferredUID.length && chosen->uid != std::string(_preferredUID.UTF8String);
    _status.stringValue = _unit ? [NSString stringWithFormat:@"%@%@ · %lu MIDI source(s) · %u voices%@", name,
        fallback ? @" (built-in fallback)" : @"", (unsigned long)_sources.size(), _engine->activeVoices(), _lastError.length ? [@"\n" stringByAppendingString:_lastError] : @""]
        : [NSString stringWithFormat:@"Reconnecting audio… %@",_lastError ?: @""];
    if (_diagnostics) {
        size_t bytes = 0; for (const auto& sample : _organ->samples) bytes += sample.pcm.size() * sizeof(int16_t);
        _diagnostics.stringValue = [NSString stringWithFormat:@"Samples: %.2f GiB   Voices: %u / %u   Dropped events: %u\nClipped frames: %u   Voice steals: %u   Output: %.0f Hz",
            double(bytes)/(1024*1024*1024),_engine->activeVoices(),_configuration.voiceLimit,_engine->droppedEvents(),_engine->clippedSamples(),_engine->stolenVoices(),_rate];
    }
}
- (void)willSleep:(id)sender { (void)sender; _sleeping = true; [self save]; [self stopAudio]; _midi.learn.store(false); _learningRoute = -1; }
- (void)didWake:(id)sender { (void)sender; _sleeping = false; _preferredRetryAfter = 0; _midi.dirty.store(true); [self tick:nil]; [self front:nil]; }
- (void)front:(id)sender { (void)sender; [_window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)app { (void)app; return YES; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    (void)sender; [self save]; [self stopAudio]; if (_port) MIDIPortDispose(_port); if (_client) MIDIClientDispose(_client);
    _port = _client = 0; return NSTerminateNow;
}
- (void)showAdvanced:(id)sender {
    (void)sender;
    if (!_advanced) {
        _advanced = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,700,620) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        _advanced.title = @"Quiet Organ · Advanced"; _advanced.releasedWhenClosed = NO; _advanced.delegate = self; NSView* v = _advanced.contentView;
        [v addSubview:label(@"Preferred sound output",NSMakeRect(24,568,280,26),18)];
        _audioPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(24,526,650,32)]; _audioPicker.target = self; _audioPicker.action = @selector(selectOutput:); [v addSubview:_audioPicker];
        [v addSubview:label(@"If unavailable, use built-in audio; reconnect automatically when it returns.",NSMakeRect(24,490,650,26),13)];
        NSMutableArray* targets = [NSMutableArray array]; NSArray* names = @[@"Lower keyboard",@"Upper keyboard",@"Pedalboard"];
        for (int i = 0; i < 3; ++i) {
            CGFloat y = 432-i*48;
            NSButton* b = button([@"Learn " stringByAppendingString:names[i]],NSMakeRect(24,y,250,32),self,@selector(beginLearn:)); b.tag = i; [v addSubview:b];
            [v addSubview:label(@"Lowest organ MIDI note",NSMakeRect(300,y+4,220,25),14)];
            NSTextField* input = [[NSTextField alloc] initWithFrame:NSMakeRect(550,y+3,70,28)]; input.integerValue = _configuration.routes[i].targetLow; [v addSubview:input]; [targets addObject:input];
        }
        _targetNotes = targets;
        NSButton* expression = button(@"Learn expression pedal",NSMakeRect(24,284,250,32),self,@selector(beginLearn:)); expression.tag = 3; [v addSubview:expression];
        [v addSubview:button(@"Cancel learning",NSMakeRect(300,284,180,32),self,@selector(cancelLearn:))];
        _learnStatus = label(@"Learn each keyboard: press its lowest key, then its highest key.\nExpression: move only the volume pedal. The first CC received is learned.",NSMakeRect(24,206,650,66),14);
        _learnStatus.maximumNumberOfLines = 3; [v addSubview:_learnStatus];
        _login = [NSButton checkboxWithTitle:@"Open automatically after login" target:self action:@selector(toggleLogin:)]; _login.frame = NSMakeRect(24,158,400,30); [v addSubview:_login];
        NSButton* graphics = [NSButton checkboxWithTitle:@"Show supplied stop graphics" target:self action:@selector(toggleGraphics:)];
        graphics.frame = NSMakeRect(24,122,400,30); graphics.state = _graphics ? NSControlStateValueOn : NSControlStateValueOff; [v addSubview:graphics];
        [v addSubview:button(@"Reset MIDI mappings",NSMakeRect(450,122,210,30),self,@selector(resetMappings:))];
        _diagnostics = label(@"",NSMakeRect(24,26,650,78),13); _diagnostics.maximumNumberOfLines = 3; [v addSubview:_diagnostics];
    }
    [_audioPicker removeAllItems]; [_audioPicker addItemWithTitle:@"Built-in audio / headphones"]; _audioPicker.lastItem.representedObject = @"";
    BOOL found = !_preferredUID.length;
    for (const auto& d : outputDevices()) {
        [_audioPicker addItemWithTitle:deviceString(d.handle,kAudioObjectPropertyName)]; _audioPicker.lastItem.representedObject = str(d.uid);
        if ([str(d.uid) isEqual:_preferredUID]) { [_audioPicker selectItem:_audioPicker.lastItem]; found = YES; }
    }
    if (!found) { [_audioPicker addItemWithTitle:[@"Unavailable: " stringByAppendingString:_preferredUID]]; _audioPicker.lastItem.representedObject = _preferredUID; [_audioPicker selectItem:_audioPicker.lastItem]; }
    _login.state = [[NSFileManager defaultManager] fileExistsAtPath:[self loginPath]] ? NSControlStateValueOn : NSControlStateValueOff;
    [_advanced center]; [_advanced makeKeyAndOrderFront:nil];
}
- (void)selectOutput:(id)sender { (void)sender; _preferredUID = _audioPicker.selectedItem.representedObject; _preferredRetryAfter = 0; [self save]; [self tick:nil]; }
- (void)beginLearn:(NSButton*)sender {
    _learningRoute = sender.tag; _calibration = {};
    Event ignored; while (_midi.learning.pop(ignored)) {}
    _midi.learn.store(true); _engine->push(Event{});
    _learnStatus.stringValue = sender.tag == 3 ? @"Move the expression pedal now." : @"Press the LOWEST key on this keyboard.";
}
- (void)cancelLearn:(id)sender { (void)sender; _midi.learn.store(false); _learningRoute = -1; _learnStatus.stringValue = @"Learning cancelled. Existing mappings retained."; }
- (void)windowWillClose:(NSNotification*)notification { if (notification.object == _advanced) [self cancelLearn:nil]; }
- (void)resetMappings:(id)sender {
    (void)sender; [self cancelLearn:nil]; [self stopAudio];
    for (int i = 0; i < 3; ++i) {
        _configuration.routes[i] = {0,uint8_t(i),36,uint8_t(i == 2 ? 67 : 96),36,uint8_t(i),true};
        _targetNotes[i].integerValue = 36;
    }
    _configuration.expression = {}; [self save]; [self tick:nil];
    _learnStatus.stringValue = @"Defaults restored: lower channel 1, upper channel 2, pedals channel 3.\nExpression: CC 11 on any channel. Use Learn to bind your console.";
}
- (void)learnTick:(id)sender {
    (void)sender; if (_learningRoute < 0) return;
    Event e;
    for (int i = 0; i < 512 && _midi.learning.pop(e); ++i) {
        if (_learningRoute == 3 && (e.status & 0xf0) == 0xb0 && e.a < 120) {
            _configuration.expression = {e.source,e.status & 15,e.a,-1};
            _learnStatus.stringValue = [NSString stringWithFormat:@"Expression learned: source %d, channel %d, CC %d.",e.source,(e.status&15)+1,e.a];
        } else if (_learningRoute < 3 && (e.status & 0xf0) == 0x90 && e.b) {
            NSInteger target = _targetNotes[_learningRoute].integerValue;
            if (target < 0 || target > 127) { _learnStatus.stringValue = @"Lowest organ note must be 0–127."; continue; }
            Route route;
            if (!_calibration.capture(e.source,e.status&15,e.a,uint8_t(_learningRoute),uint8_t(target),route)) {
                _learnStatus.stringValue = [NSString stringWithFormat:@"Lowest key: %d, channel %d. Now press the HIGHEST key\non the same keyboard. (Lowest organ note 36 is C.)",_calibration.low,_calibration.channel+1]; continue;
            }
            _configuration.routes[_learningRoute] = route;
            _learnStatus.stringValue = [NSString stringWithFormat:@"Learned source %d, channel %d, notes %d–%d → %d–%d.",route.source,route.channel+1,route.low,route.high,route.targetLow,route.targetLow+route.high-route.low];
        } else continue;
        BOOL wasExpression = _learningRoute == 3;
        _midi.learn.store(false); _learningRoute = -1; [self stopAudio]; [self save]; [self tick:nil];
        if (wasExpression) _engine->push(e);
        break;
    }
}
- (void)toggleGraphics:(NSButton*)sender { _graphics = sender.state == NSControlStateValueOn; [self rebuildStops]; [self save]; }
- (NSString*)loginPath { return testStateDirectory ? [testStateDirectory stringByAppendingPathComponent:@"test-login.plist"] : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/local.quietorgan.player.plist"]; }
- (void)toggleLogin:(NSButton*)sender {
    NSString* path = [self loginPath]; NSFileManager* fm = NSFileManager.defaultManager; NSError* error = nil;
    if (sender.state == NSControlStateValueOn) {
        NSDictionary* job = @{@"Label":@"local.quietorgan.player", @"ProgramArguments":@[NSBundle.mainBundle.executablePath], @"RunAtLoad":@YES};
        NSData* data = [NSPropertyListSerialization dataWithPropertyList:job format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error];
        if (![data writeToFile:path options:NSDataWritingAtomic error:&error]) { sender.state = NSControlStateValueOff; [self alert:error.localizedDescription]; }
    } else if ([fm fileExistsAtPath:path] && ![fm removeItemAtPath:path error:&error]) [self alert:error.localizedDescription];
    // launchd reads this at the next login. Avoid starting a duplicate process now.
}
@end

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc == 3 && std::string(argv[1]) == "--preview") { previewMode = true; testStateDirectory = [NSString stringWithUTF8String:argv[2]]; }
        if (argc == 3 && std::string(argv[1]) == "--validate-organ") {
            try {
                auto bank = loadManifest(argv[2]); auto engine = std::make_unique<Engine>();
                engine->configure(bank.get(),Configuration{},48000,{0,0},.12);
                printf("Valid organ: %s, %zu stops, %zu samples\n",bank->name.c_str(),bank->stops.size(),bank->samples.size()); return 0;
            } catch (const std::exception& e) { fprintf(stderr,"%s\n",e.what()); return 1; }
        }
        [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        OrganApp* delegate = [[OrganApp alloc] init]; NSApp.delegate = delegate; [NSApp run];
    }
    return 0;
}
