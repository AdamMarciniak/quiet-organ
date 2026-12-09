#import "Localization.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import "TabletServer.h"
#import "StopNames.h"
#import "OrganUpdater.h"
#import "LibraryTransfer.h"
#import "PerformanceLog.h"
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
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
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <memory>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <stdexcept>

using namespace qo;
static NSString* const savedCouplersKey = @"pedalCouplers"; // Shared by current and earlier settings files.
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
@interface CouplerButton : NSButton
@property(copy) void (^showVolume)(NSButton*);
@end
@implementation CouplerButton
- (void)mouseDown:(NSEvent*)event {
    if (!self.enabled) return;
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:.5];
    [self highlight:YES];
    for (;;) {
        NSEvent* next = [self.window nextEventMatchingMask:NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged
            untilDate:deadline inMode:NSEventTrackingRunLoopMode dequeue:YES];
        if (!next) {
            [self highlight:NO];
            if (self.enabled && self.showVolume) self.showVolume(self);
            return;
        }
        BOOL inside = NSPointInRect([self convertPoint:next.locationInWindow fromView:nil],self.bounds);
        if (!inside || next.type == NSEventTypeLeftMouseUp) {
            [self highlight:NO];
            if (inside && self.enabled) [self sendAction:self.action to:self.target];
            return;
        }
    }
}
- (void)rightMouseDown:(NSEvent*)event {
    if (self.enabled && self.showVolume) self.showVolume(self);
}
@end
// Scale the native slider in its own coordinates so the knob and track grow together.
static constexpr CGFloat consoleSliderHeight = 44;
@interface ConsoleVolumeSlider : NSSlider {
    CGFloat _grabOffset;
}
@end
@implementation ConsoleVolumeSlider
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    constexpr CGFloat scale = 1.75;
    [self setBoundsSize:NSMakeSize(size.width / scale, size.height / scale)];
}
- (void)adjustAtX:(CGFloat)x {
    NSSliderCell* cell = (NSSliderCell*)self.cell;
    NSRect track = [cell barRectFlipped:self.isFlipped];
    CGFloat knobWidth = NSWidth([cell knobRectFlipped:self.isFlipped]);
    CGFloat travel = NSWidth(track) - knobWidth;
    if (travel <= 0) return;
    CGFloat fraction = std::clamp((x - _grabOffset - NSMinX(track) - knobWidth/2) / travel, 0., 1.);
    double value = self.minValue + fraction * (self.maxValue - self.minValue);
    if (self.doubleValue == value) return;
    self.doubleValue = value;
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent*)event {
    if (!self.enabled) return;
    CGFloat x = [self convertPoint:event.locationInWindow fromView:nil].x;
    NSRect knob = [(NSSliderCell*)self.cell knobRectFlipped:self.isFlipped];
    _grabOffset = (x >= NSMinX(knob) && x <= NSMaxX(knob)) ? x - NSMidX(knob) : 0;
    [self adjustAtX:x];
}
- (void)mouseDragged:(NSEvent*)event {
    if (self.enabled) [self adjustAtX:[self convertPoint:event.locationInWindow fromView:nil].x];
}
- (void)mouseUp:(NSEvent*)event {
    if (self.enabled) [self adjustAtX:[self convertPoint:event.locationInWindow fromView:nil].x];
}
@end

@interface OrganProgressRing : NSView
@property(nonatomic) NSInteger percent;
@end
@implementation OrganProgressRing
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect circle = NSInsetRect(self.bounds,4,4);
    NSBezierPath* track = [NSBezierPath bezierPathWithOvalInRect:circle];
    track.lineWidth = 6;
    [NSColor.separatorColor setStroke]; [track stroke];
    if (_percent > 0) {
        NSBezierPath* arc = [NSBezierPath bezierPath];
        [arc appendBezierPathWithArcWithCenter:NSMakePoint(NSMidX(circle),NSMidY(circle))
            radius:NSWidth(circle)/2 startAngle:90 endAngle:90-3.6*_percent clockwise:YES];
        arc.lineWidth = 6;
        [NSColor.controlAccentColor setStroke]; [arc stroke];
    }
    NSString* text = [NSString stringWithFormat:@"%ld%%",(long)_percent];
    NSDictionary* style = @{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightSemibold],
                            NSForegroundColorAttributeName:NSColor.labelColor};
    NSSize size = [text sizeWithAttributes:style];
    [text drawAtPoint:NSMakePoint(NSMidX(circle)-size.width/2,NSMidY(circle)-size.height/2) withAttributes:style];
}
@end
@interface MemoryButton : NSButton
@property BOOL occupied, selectedMemory, choosingDestination;
@end
@implementation MemoryButton
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath* circle = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(self.bounds,3,3)];
    NSColor* accent = self.choosingDestination ? [NSColor colorWithSRGBRed:1 green:.80 blue:.06 alpha:1] : NSColor.controlAccentColor;
    BOOL highlighted = self.choosingDestination || self.selectedMemory;
    [(highlighted ? [accent colorWithAlphaComponent:.18] : NSColor.controlBackgroundColor) setFill];
    [circle fill];
    [(highlighted ? accent : NSColor.separatorColor) setStroke];
    circle.lineWidth = highlighted ? 2.5 : 1;
    [NSGraphicsContext saveGraphicsState];
    if (self.choosingDestination) {
        NSShadow* glow = [NSShadow new];
        glow.shadowColor = accent;
        glow.shadowOffset = NSZeroSize;
        glow.shadowBlurRadius = 4;
        [glow set];
    }
    [circle stroke];
    [NSGraphicsContext restoreGraphicsState];
    NSDictionary* attrs = @{NSFontAttributeName:[NSFont boldSystemFontOfSize:15],
                            NSForegroundColorAttributeName:self.enabled ? NSColor.labelColor : NSColor.disabledControlTextColor};
    NSSize size = [self.title sizeWithAttributes:attrs];
    [self.title drawAtPoint:NSMakePoint(NSMidX(self.bounds)-size.width/2,NSMidY(self.bounds)-size.height/2+(self.isFlipped?-3:3)) withAttributes:attrs];
    CGFloat dotY = self.isFlipped ? NSMaxY(self.bounds)-14 : NSMinY(self.bounds)+8;
    NSBezierPath* dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(self.bounds)-3,dotY,6,6)];
    [NSColor.labelColor setStroke]; [dot stroke];
    if (self.occupied) { [NSColor.labelColor setFill]; [dot fill]; }
}
@end
enum class StopArtwork : int { Plain, Supplied, Glass };

@interface StopButton : NSButton {
    NSPoint _origin;
    NSInteger _parameter;
    BOOL _dragging;
    NSPanel* _tip;
    NSTextField* _tipText;
}
@property float levelDb, brightnessDb;
@property(strong) NSImage* glassLens;
@property(copy) void (^adjust)(NSInteger, float, bool);
@end
@implementation StopButton
- (BOOL)isFlipped { return YES; }
- (CGFloat)dialScale { return std::max(0.01, std::min(NSWidth(self.bounds), NSHeight(self.bounds)-20) / 56); }
- (NSPoint)dialCenter { return NSMakePoint(NSMidX(self.bounds), (NSHeight(self.bounds)-20)/2); }
- (void)mouseDown:(NSEvent*)event {
    if (!self.enabled) return;
    _origin = [self convertPoint:event.locationInWindow fromView:nil];
    NSPoint c = self.dialCenter;
    CGFloat x = (_origin.x-c.x)/self.dialScale, y = (_origin.y-c.y)/self.dialScale;
    CGFloat radius = std::hypot(x,y);
    _dragging = NO;
    _parameter = -1;
    if (radius <= (self.glassLens ? 17 : 14) || _origin.y >= NSHeight(self.bounds)-20) _parameter = 0;
    else if (radius >= 17 && radius <= 29 && fabs(x) >= 4) _parameter = x < 0 ? 5 : 6;
}
- (void)showDragTip:(NSString*)text event:(NSEvent*)event {
    if (!_tip) {
        _tip = [[NSPanel alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        _tip.opaque = NO; _tip.backgroundColor = NSColor.clearColor; _tip.hasShadow = YES;
        _tip.ignoresMouseEvents = YES; _tip.releasedWhenClosed = NO;
        _tipText = [NSTextField labelWithString:@""];
        _tipText.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
        _tipText.textColor = NSColor.whiteColor; _tipText.alignment = NSTextAlignmentCenter;
        NSView* content = _tip.contentView;
        content.wantsLayer = YES; content.layer.backgroundColor = [NSColor colorWithWhite:.14 alpha:.96].CGColor;
        content.layer.cornerRadius = 6;
        [content addSubview:_tipText];
        [self.window addChildWindow:_tip ordered:NSWindowAbove];
    }
    _tipText.stringValue = text; [_tipText sizeToFit];
    CGFloat w = NSWidth(_tipText.frame)+18, h = NSHeight(_tipText.frame)+8;
    NSPoint cursor = [self.window convertPointToScreen:event.locationInWindow];
    NSRect screen = self.window.screen.visibleFrame;
    CGFloat x = std::clamp(cursor.x-w/2,NSMinX(screen),std::max(NSMinX(screen),NSMaxX(screen)-w));
    CGFloat y = cursor.y-h-14;
    if (y < NSMinY(screen)) y = cursor.y+12;
    [_tip setFrame:NSMakeRect(x,y,w,h) display:NO];
    [_tipText setFrame:NSMakeRect(0,4,w,h-8)]; [_tip orderFront:nil];
}
- (void)hideDragTip {
    if (!_tip) return;
    [_tip.parentWindow removeChildWindow:_tip]; [_tip orderOut:nil]; _tip = nil; _tipText = nil;
}
- (void)viewWillMoveToWindow:(NSWindow*)window {
    if (window != self.window) [self hideDragTip];
    [super viewWillMoveToWindow:window];
}
- (void)mouseDragged:(NSEvent*)event {
    if (!self.enabled || _parameter < 0) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!_dragging && std::hypot(p.x-_origin.x,p.y-_origin.y)<2.5) return;
    _dragging = YES;
    if (!_parameter) return;
    NSPoint c = self.dialCenter;
    CGFloat dx = _parameter == 5 ? c.x-p.x : p.x-c.x;
    double angle = std::atan2(c.y-p.y,std::max(0.01,dx))*180/M_PI;
    double fraction = std::clamp((angle+50)/120,0.,1.);
    if (self.adjust) self.adjust(_parameter,float(fraction*24-12),false);
    [self showDragTip:[NSString stringWithFormat:@"%@ %.0f%%",_parameter==5 ? QOL(@"Volume") : QOL(@"Brightness"),fraction*100] event:event];
}
- (void)mouseUp:(NSEvent*)event {
    [self hideDragTip];
    if (self.enabled && _dragging && _parameter > 0) {
        if (self.adjust) self.adjust(_parameter,_parameter==5 ? self.levelDb : self.brightnessDb,true);
    } else if (self.enabled && !_dragging && _parameter == 0 &&
               NSPointInRect([self convertPoint:event.locationInWindow fromView:nil],self.bounds)) [self performClick:nil];
    _parameter = -1; _dragging = NO;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform* transform = [NSAffineTransform transform];
    [transform translateXBy:self.dialCenter.x yBy:self.dialCenter.y];
    [transform scaleBy:self.dialScale]; [transform concat];
    BOOL on = self.state == NSControlStateValueOn;
    for (int side=0; side<2; ++side) {
        CGFloat start = side ? 50 : 130, sweep = side ? -120 : 120;
        CGFloat fraction = ((side ? self.brightnessDb : self.levelDb)+12)/24;
        CGFloat end = start + sweep*fraction;
        NSColor* color = side ? [NSColor colorWithSRGBRed:.29 green:.74 blue:.79 alpha:1] :
                                [NSColor colorWithSRGBRed:.94 green:.55 blue:.20 alpha:1];
        for (int filled=0; filled<2; ++filled) {
            if (filled && fraction <= 0) continue;
            NSBezierPath* arc = [NSBezierPath bezierPath];
            [arc appendBezierPathWithArcWithCenter:NSZeroPoint radius:23 startAngle:start
                endAngle:filled ? end : start+sweep clockwise:side!=0];
            arc.lineWidth = 7.5; arc.lineCapStyle = NSLineCapStyleRound;
            [(filled ? color : [NSColor colorWithWhite:.12 alpha:.14]) setStroke]; [arc stroke];
        }
        CGFloat theta = end*M_PI/180;
        [NSColor.whiteColor setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(23*cos(theta)-2.9,23*sin(theta)-2.9,5.8,5.8)] fill];
    }
    if (self.glassLens) {
        CGFloat side = self.glassLens.size.height;
        [self.glassLens drawInRect:NSMakeRect(-17,-17,34,34) fromRect:NSMakeRect(on ? side : 0,0,side,side)
                        operation:NSCompositingOperationSourceOver fraction:self.enabled ? 1 : .6 respectFlipped:YES hints:nil];
    } else {
        NSColor* blue = [NSColor colorWithSRGBRed:.14 green:.38 blue:.92 alpha:1];
        NSBezierPath* face = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(-12.5,-12.5,25,25)];
        [(on ? blue : [NSColor colorWithWhite:.95 alpha:1]) setFill]; [face fill];
        NSString* state = on ? QOL(@"On") : QOL(@"Off");
        NSDictionary* attrs = @{NSFontAttributeName:[NSFont boldSystemFontOfSize:5.5],NSForegroundColorAttributeName:on ? NSColor.whiteColor : NSColor.darkGrayColor};
        NSSize size = [state sizeWithAttributes:attrs];
        [state drawAtPoint:NSMakePoint(-size.width/2,-size.height/2) withAttributes:attrs];
    }
    [NSGraphicsContext restoreGraphicsState];
    NSImage* graphic = on && self.alternateImage ? self.alternateImage : self.image;
    if (graphic) [graphic drawInRect:NSMakeRect(NSMaxX(self.bounds)-17,1,16,16) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    NSMutableParagraphStyle* style = [[NSMutableParagraphStyle alloc] init];
    style.alignment = NSTextAlignmentCenter; style.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.title drawInRect:NSMakeRect(1,NSHeight(self.bounds)-20,NSWidth(self.bounds)-2,20)
            withAttributes:@{NSFontAttributeName:self.font,NSForegroundColorAttributeName:on ? NSColor.controlAccentColor : NSColor.labelColor,NSParagraphStyleAttributeName:style}];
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
static constexpr double bytesPerGiB = 1024.0 * 1024 * 1024;

static NSString* memorySize(uint64_t bytes) {
    return [NSString stringWithFormat:@"%.2f GiB", bytes / bytesPerGiB];
}

static double cpuSeconds(const timeval& time) {
    return time.tv_sec + time.tv_usec / 1000000.0;
}

struct CpuUsage {
    double wall = 0, process = 0;
    host_cpu_load_info_data_t host{};
    bool processValid = false, hostValid = false;

    double appPercent = -1, systemPercent = -1;

    NSString* sample() {
        CpuUsage next;
        next.wall = NSProcessInfo.processInfo.systemUptime;
        rusage usage{};
        next.processValid = getrusage(RUSAGE_SELF, &usage) == 0;
        next.process = cpuSeconds(usage.ru_utime) + cpuSeconds(usage.ru_stime);
        auto hostPort = mach_host_self();
        mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
        next.hostValid = host_statistics(hostPort, HOST_CPU_LOAD_INFO,
            reinterpret_cast<host_info_t>(&next.host), &count) == KERN_SUCCESS && count == HOST_CPU_LOAD_INFO_COUNT;
        mach_port_deallocate(mach_task_self(), hostPort);

        NSString* app = next.processValid ? QOL(@"Sampling…") : QOL(@"Unavailable");
        if (processValid && next.processValid && next.wall > wall) {
            next.appPercent = 100 * (next.process - process) / (next.wall - wall);
            app = [NSString stringWithFormat:@"%.1f%%", next.appPercent];
        }

        NSString* system = next.hostValid ? QOL(@"Sampling…") : QOL(@"Unavailable");
        if (hostValid && next.hostValid) {
            uint64_t total = 0;
            for (size_t state = 0; state < CPU_STATE_MAX; ++state)
                total += uint32_t(next.host.cpu_ticks[state] - host.cpu_ticks[state]);
            uint32_t idle = next.host.cpu_ticks[CPU_STATE_IDLE] - host.cpu_ticks[CPU_STATE_IDLE];
            if (total) {
                next.systemPercent = 100.0 * (total - idle) / total;
                system = [NSString stringWithFormat:@"%.1f%%", next.systemPercent];
            }
        }
        *this = next;
        return [NSString stringWithFormat:QOL(@"App CPU  %@ (100%% = one logical CPU)\nSystem CPU  %@ across %lu logical CPUs"),
            app, system, (unsigned long)NSProcessInfo.processInfo.activeProcessorCount];
    }
};

static NSString* thermalState() {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: return @"Normal";
        case NSProcessInfoThermalStateFair: return @"Fair";
        case NSProcessInfoThermalStateSerious: return @"Serious";
        case NSProcessInfoThermalStateCritical: return @"Critical";
    }
    return @"Unavailable";
}

struct AudioBridge {
    Engine* engine = nullptr;
    std::atomic<uint64_t> callbacks{0};
    std::atomic<int64_t> outputLeadUs{-1}, noteLatencyUs{-1};
    double usPerTick = 0;
    double ticksPerFrame = 0; // Written only while output is stopped.
    std::atomic<bool> measure{false};
    std::atomic<uint32_t> renderFrames{0}, peakLoad{0}, peakVoices{0}, overBudget{0};
};

static void recordPeak(std::atomic<uint32_t>& peak, uint32_t value) noexcept {
    uint32_t previous = peak.load(std::memory_order_relaxed);
    while (value > previous && !peak.compare_exchange_strong(previous, value, std::memory_order_relaxed)) {}
}
struct MidiBridge {
    Engine* engine = nullptr;
    EventQueue<512> learning;
    std::atomic<bool> accepting{false}, learn{false}, dirty{true};
};
struct MidiSource { MidiBridge* bridge; int32_t uid; MidiParser parser; };
static OSStatus audioRender(void* context, AudioUnitRenderActionFlags*, const AudioTimeStamp* stamp, UInt32,
                            UInt32 frames, AudioBufferList* buffers) {
    auto* bridge = static_cast<AudioBridge*>(context);
    if (buffers && buffers->mNumberBuffers == 2 && buffers->mBuffers[0].mData && buffers->mBuffers[1].mData &&
        buffers->mBuffers[0].mDataByteSize >= frames * sizeof(float) && buffers->mBuffers[1].mDataByteSize >= frames * sizeof(float)) {
        bool measure = frames && bridge->measure.load(std::memory_order_relaxed) && bridge->ticksPerFrame > 0;
        uint64_t started = measure ? mach_absolute_time() : 0;
        bridge->engine->render(static_cast<float*>(buffers->mBuffers[0].mData), static_cast<float*>(buffers->mBuffers[1].mData), frames);
        if (measure) {
            double elapsed = mach_absolute_time() - started;
            bool timed = stamp && (stamp->mFlags & kAudioTimeStampHostTimeValid);
            auto delayUs = [&](uint64_t from) -> int64_t {
                if (!timed || !from || stamp->mHostTime < from) return -1;
                return int64_t((stamp->mHostTime - from) * bridge->usPerTick);
            };
            bridge->outputLeadUs.store(delayUs(started), std::memory_order_relaxed);
            uint64_t note = bridge->engine->renderedInputTime();
            if (note || !timed) bridge->noteLatencyUs.store(delayUs(note), std::memory_order_relaxed);
            double budget = frames * bridge->ticksPerFrame;
            // Store hundredths of one percent so the callback uses lock-free integer atomics.
            recordPeak(bridge->peakLoad, uint32_t(std::min(10000 * elapsed / budget, double(UINT32_MAX))));
            recordPeak(bridge->peakVoices, bridge->engine->activeVoices());
            if (elapsed > budget) bridge->overBudget.fetch_add(1, std::memory_order_relaxed);
            bridge->renderFrames.store(frames, std::memory_order_relaxed);
        }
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
            Event event;
            if ((status & 0xf0) == 0x90 && b) event.inputHostTime = mach_absolute_time();
            event.type = EventType::Midi; event.source = source->uid; event.status = status; event.a = a; event.b = b;
            if (bridge->learn.load(std::memory_order_relaxed)) {
                event.inputHostTime = mach_absolute_time();
                bridge->learning.push(event);
            }
            else if (bridge->accepting.load(std::memory_order_relaxed)) bridge->engine->push(event);
        });
        packet = MIDIPacketNext(packet);
    }
}
static void midiNotify(const MIDINotification*, void* context) { static_cast<MidiBridge*>(context)->dirty.store(true); }

static std::array<uint64_t, 2> stopsFromIDs(const Organ& organ, NSArray* ids) {
    std::array<uint64_t, 2> stops{};
    for (size_t i = 0; i < organ.stops.size(); ++i)
        if ([ids containsObject:str(organ.stops[i].id)]) stops[i / 64] |= uint64_t(1) << (i % 64);
    return stops;
}

@interface OrganApp : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    std::unique_ptr<Engine> _engine;
    std::unique_ptr<Organ> _organ;
    std::shared_ptr<const std::vector<SampleSource>> _sampleSources;
    Configuration _configuration;
    AudioBridge _audio;
    MidiBridge _midi;
    std::vector<std::unique_ptr<MidiSource>> _sources;
    MIDIClientRef _client;
    MIDIPortRef _port;
    AudioUnit _unit;
    AudioDeviceID _device, _bufferDevice;
    UInt32 _originalFrames, _requestedFrames, _appliedFrames;
    NSPopUpButton* _bufferPicker;
    double _rate;
    uint64_t _lastCallbacks;
    unsigned _stalled;
    NSTimeInterval _preferredRetryAfter;
    bool _sleeping, _loading, _loadingStops, _loadOnDemand, _stopsPending;
    std::array<uint64_t, 2> _stops, _playingStops;
    float _master;
    float _savedExpression;
    bool _mixNeedsSave;
    bool _restoreExpression;
    NSString* _preferredUID;
    NSString* _organPath;
    NSString* _settingsPath;
    NSString* _lastError;
    NSMutableDictionary* _organStates;
    NSDictionary* _organDefaults;
    NSMutableArray* _library;
    TabletServer* _tablet;
    OrganUpdater* _updater;
    LibraryTransfer* _libraryTransfer;
    NSButton* _tabletLight;
    NSPopover* _statusPopover;
    NSTextField* _statusDetail;
    NSWindow* _window;
    NSWindow* _advanced;
    NSWindow* _soundWindow;
    float _heldPeak;
    NSPopUpButton* _tremSource;
    NSNumber* _pendingTremSource;
    NSPopUpButton* _voicePicker;
    NSMutableArray<NSControl*>* _soundControls;
    NSMutableArray<NSTextField*>* _soundValues;
    NSPanel* _performance;
    NSTimer* _performanceTimer;
    PerformanceLog* _performanceLog;
    NSButton* _logToggle;
    NSTextField* _logStatus;
    CpuUsage _cpuUsage;
    uint64_t _sampleBytes, _peakFootprint, _overBudget;
    uint32_t _peakLoad, _peakVoices;
    uint32_t _initialDropped, _initialStolen, _initialClipped;
    NSTextField* _memoryStats;
    NSTextField* _cpuStats;
    NSTextField* _renderStats;
    NSTextField* _voiceStats;
    NSTextField* _latencyStats;
    NSTextField* _status;
    BOOL _hasCompletedMidiSetup;
    NSButton* _midiSetupShortcut;
    NSPanel* _midiSetup;
    NSTextField* _setupProgress;
    NSTextField* _setupPrompt;
    NSTextField* _setupHint;
    NSButton* _setupAction;
    std::array<Route, 3> _setupRoutes;
    Event _setupPedal;
    uint64_t _promptStarted;
    NSTextField* _diagnostics;
    NSScrollView* _scroll;
    NSView* _organLoadingView;
    OrganProgressRing* _organProgress;
    NSArray<NSButton*>* _couplerButtons;
    NSPopover* _couplerPopover;
    NSButton* _couplerVolumeSwitch;
    NSSlider* _couplerVolumeSlider;
    NSTextField* _couplerVolumeLabel;
    NSNumber* _recalledCouplers;
    NSMutableArray<NSButton*>* _stopButtons;
    NSDictionary<NSString*,NSString*>* _stopNameCatalog;
    NSDictionary<NSString*,NSString*>* _polishCatalog;
    NSArray<NSString*>* _polishStopNames;
    NSArray<NSString*>* _organChoiceNames;
    NSArray<NSString*>* _englishStopNames;
    BOOL _originalStopNames;
    NSPopUpButton* _organPicker;
    NSString* _organMenuVersion;
    NSPopUpButton* _registration;
    NSView* _consoleSettings;
    NSMutableArray<MemoryButton*>* _memoryButtons;
    NSButton* _saveMemory;
    NSTextField* _memoryHint;
    BOOL _choosingMemory;
    NSPopUpButton* _audioPicker;
    NSSlider* _volume;
    NSSlider* _reverbSlider;
    NSTextField* _reverbLabel;
    NSArray<NSTextField*>* _divisionVolumeLabels;
    NSMutableArray<NSSlider*>* _divisionSliders;
    StopArtwork _artwork;
    NSPopUpButton* _artworkPicker;
    NSDictionary<NSString*,NSString*>* _artCatalog;
    NSDictionary* _pendingMemory;
    bool _hasSavedOrgan;
    float _lastReportedExpression;
    NSArray<NSTextField*>* _targetNotes;
    NSButton* _login;
    NSButton* _onDemandCheckbox;
    NSButton* _openOrganButton;
    NSButton* _recallButton;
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
    NSUInteger _setupDivision;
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
        _master = .12; _savedExpression = 1; _restoreExpression = true; _stops = {5, 0};
        _configuration.routes[0] = {0, 0, 36, 96, 36, 0, true};
        _configuration.routes[1] = {0, 1, 36, 96, 36, 1, true};
        _configuration.routes[2] = {0, 2, 36, 67, 36, 2, true};
        NSURL* stopNames = [NSBundle.mainBundle URLForResource:@"stop_names" withExtension:@"xml"];
        _stopNameCatalog = loadStopNames(stopNames);
        _artCatalog = loadStopArtwork(stopNames);
        if (QOPolish()) _polishCatalog = loadStopNames(stopNames, YES);
        _originalStopNames = [NSUserDefaults.standardUserDefaults boolForKey:@"TabletUsesOriginalStopNames"];
        _organStates = [NSMutableDictionary dictionary]; _library = [NSMutableArray array];
        _preferredUID = @""; _organPath = @"";
        NSString* directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/QuietOrgan"];
        if (testStateDirectory) directory = testStateDirectory;
        _settingsPath = [directory stringByAppendingPathComponent:@"settings.json"];
        _organDefaults = [self preferences];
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
    _hasCompletedMidiSetup = numeric(root[@"hasCompletedMidiSetup"], 0) != 0;
    _hasSavedOrgan = [root[@"lastOrganPath"] isKindOfClass:NSString.class];
    _organPath = stringValue(root[@"lastOrganPath"]);
    _organStates = [dictionaryValue(root[@"organs"]) mutableCopy];
    for (id item in arrayValue(root[@"library"])) {
        NSDictionary* d = dictionaryValue(item);
        if ([stringValue(d[@"path"]) length]) [_library addObject:@{@"path":stringValue(d[@"path"]), @"name":stringValue(d[@"name"], @"Organ")}];
    }
    [self applyPreferences:root];
    // Older sessions stored one shared set of preferences. Freeze it as the starting
    // point for organs without their own snapshot, including across future launches.
    _organDefaults = dictionaryValue(root[@"organDefaults"]).count ? [root[@"organDefaults"] copy] : [self preferences];
}
- (void)applyPreferences:(NSDictionary*)root {
    _computerEnabled = numeric(root[@"computerKeys"],0) != 0;
    _computerDivisionIndex = std::clamp(int(numeric(root[@"computerDivision"],0)),0,2);
    _computerOctaveIndex = std::clamp(int(numeric(root[@"computerOctave"],1)),0,3);
    _preferredUID = stringValue(root[@"preferredOutputUID"]);
    _configuration.reverb = std::clamp(float(numeric(root[@"reverb"],0)),0.f,1.f);
    _master = std::clamp(float(numeric(root[@"master"], .12)), 0.f, 1.f);
    NSArray* divisionVolumes = arrayValue(root[@"divisionVolumes"]);
    for (NSUInteger i = 0; i < std::min(divisionVolumes.count, NSUInteger(3)); ++i)
        _configuration.divisionVolumes[i] = std::clamp(float(numeric(divisionVolumes[i],1)),0.f,1.f);
    NSArray* mixes = arrayValue(root[@"couplerVolumes"]);
    for (NSUInteger d = 0; d < _configuration.couplerVolumes.size(); ++d) {
        NSDictionary* mix = d < mixes.count ? dictionaryValue(mixes[d]) : nil;
        _configuration.couplerVolumes[d] = {numeric(mix[@"enabled"],0) != 0,
            std::clamp(float(numeric(mix[@"level"],_configuration.divisionVolumes[d])),0.f,1.f)};
    }
    _savedExpression = std::clamp(float(numeric(root[@"expressionLevel"], 1)), 0.f, 1.f);
    int frames = int(numeric(root[@"bufferFrames"],0));
    _requestedFrames = frames == 256 || frames == 512 ? frames : 0;
    int legacy = numeric(root[@"showStopGraphics"], 0) != 0 ? int(StopArtwork::Supplied) : int(StopArtwork::Plain);
    _artwork = StopArtwork(std::clamp(int(numeric(root[@"stopArtwork"], legacy)),0,2));
    _loadOnDemand = numeric(root[@"loadStopsOnDemand"], 0) != 0;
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
    if (!_organ) return;
    NSMutableDictionary* state = [self currentState];
    state[@"preferences"] = [self preferences];
    state[@"stops"] = [self enabledStopIDs];
    state[savedCouplersKey] = @(_configuration.couplers);
    state[@"sound"] = [self soundSnapshot];
    state[@"memory"] = @(_registration.indexOfSelectedItem);
}
- (NSArray*)couplerVolumeSnapshot {
    NSMutableArray* mixes = [NSMutableArray arrayWithCapacity:2];
    for (const auto& mix : _configuration.couplerVolumes)
        [mixes addObject:@{@"enabled":@(mix.enabled), @"level":@(mix.level)}];
    return mixes;
}
- (NSDictionary*)preferences {
    NSMutableArray* routes = [NSMutableArray array];
    for (size_t i = 0; i < 3; ++i) {
        const auto& r = _configuration.routes[i];
        [routes addObject:@{@"source":@(r.source), @"channel":@(r.channel), @"low":@(r.low), @"high":@(r.high), @"targetLow":@(r.targetLow)}];
    }
    const auto& x = _configuration.expression;
    return @{@"computerKeys":@(_computerEnabled), @"computerDivision":@(_computerDivisionIndex), @"computerOctave":@(_computerOctaveIndex), @"version":@1, @"preferredOutputUID":_preferredUID,
        @"master":@(_master), @"reverb":@(_configuration.reverb), @"divisionVolumes":@[@(_configuration.divisionVolumes[0]),@(_configuration.divisionVolumes[1]),@(_configuration.divisionVolumes[2])],
        @"couplerVolumes":[self couplerVolumeSnapshot], @"expressionLevel":@(_savedExpression), @"showStopGraphics":@(_artwork == StopArtwork::Supplied), @"stopArtwork":@(int(_artwork)), @"bufferFrames":@(_requestedFrames), @"loadStopsOnDemand":@(_loadOnDemand), @"routes":routes,
        @"expression":@{@"source":@(x.source), @"channel":@(x.channel), @"controller":@(x.controller)}};
}
- (void)captureExpression {
    float reported = _engine->expressionLevel();
    if (_unit && !_restoreExpression && reported != _lastReportedExpression) _savedExpression = reported;
    _lastReportedExpression = reported;
}
- (void)mixChanged {
    // Apply fader events immediately; the existing one-second settings flush
    // also runs on organ changes, sleep and quit through save.
    _mixNeedsSave = true;
    [_tablet publish];
}
- (void)save {
    _mixNeedsSave = false;
    [_tablet publish];
    [self captureExpression]; [self storeCurrent];
    NSMutableDictionary* root = [[self preferences] mutableCopy];
    root[@"hasCompletedMidiSetup"] = @(_hasCompletedMidiSetup);
    [root addEntriesFromDictionary:@{@"organs":_organStates, @"organDefaults":_organDefaults, @"library":_library, @"lastOrganPath":_organPath}];
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
    NSFileManager* files = NSFileManager.defaultManager;
    [files createDirectoryAtPath:[_settingsPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:&error];
    NSData* previous = [NSData dataWithContentsOfFile:_settingsPath];
    if (previous && [NSJSONSerialization JSONObjectWithData:previous options:0 error:nil])
        [previous writeToFile:[_settingsPath stringByAppendingString:@".backup"] options:NSDataWritingAtomic error:nil];
    if (!data || ![data writeToFile:_settingsPath options:NSDataWritingAtomic error:&error])
        _lastError = [@"Settings were not saved: " stringByAppendingString:error.localizedDescription ?: QOL(@"unknown error")];
}
- (void)applicationDidFinishLaunching:(NSNotification*)notification {
    (void)notification; [self readSettings];
    NSMenu* menu = [[NSMenu alloc] init]; NSMenuItem* appMenuItem = [[NSMenuItem alloc] init]; [menu addItem:appMenuItem];
    NSMenu* appMenu = [[NSMenu alloc] init]; [appMenu addItemWithTitle:QOL(@"Quit Quiet Organ") action:@selector(terminate:) keyEquivalent:@"q"];
    [appMenu insertItemWithTitle:QOL(@"Tablet Remote…") action:@selector(tabletSettings:) keyEquivalent:@"" atIndex:0].target = self;
    _tablet = [TabletServer new];
    __weak OrganApp* owner = self;
    _libraryTransfer = [[LibraryTransfer alloc] initWithOrganDirectory:[self installedOrganDirectory]];
    _libraryTransfer.libraryPaths = ^{ return [owner shareableOrganPaths]; };
    _libraryTransfer.installed = ^(NSString* path, NSString* name) {
        OrganApp* app=owner; if(!app)return;
        [app registerLibraryPath:path name:name]; [app rebuildOrganPicker]; [app save];
    };
    [appMenu insertItemWithTitle:QOL(@"Wi-Fi organ transfer…") action:@selector(showLibraryTransfer:) keyEquivalent:@"" atIndex:0].target=self;
    [self recoverInstalledOrgans];
    _tablet.statusChanged = ^{ [owner updateTabletLight]; };
    _tablet.snapshot = ^{ return [owner tabletSnapshot]; };
    _tablet.busy = ^BOOL{ OrganApp* app = owner; return !app || app->_loading; };
    _tablet.command = ^(NSDictionary* command){ [owner tabletCommand:command]; };
    _tablet.failure = ^(NSString* error){ [owner alert:QODiagnostic(error,QOPolish())]; };
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"AutomaticTabletRemote":@YES}];
    if (!previewMode && [NSUserDefaults.standardUserDefaults boolForKey:@"AutomaticTabletRemote"]) [_tablet start];
    appMenuItem.submenu = appMenu; NSApp.mainMenu = menu;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,1000,740)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Quiet Organ"; _window.minSize = NSMakeSize(1000,650); _window.delegate = self;
    if (!previewMode) [_window setFrameAutosaveName:@"QuietOrganMainWindow"];
    BOOL restoredFrame = !previewMode && [_window setFrameUsingName:@"QuietOrganMainWindow"];
    if (!restoredFrame) [_window center];
    NSView* view = _window.contentView;
    _tabletLight = [NSButton buttonWithTitle:@"" target:self action:@selector(showConnectionStatus:)];
    _tabletLight.frame = NSMakeRect(10,NSHeight(view.bounds)-42,44,42);
    _tabletLight.bordered = NO; _tabletLight.imagePosition = NSImageOnly;
    _tabletLight.autoresizingMask = NSViewMinYMargin;
    [view addSubview:_tabletLight]; [self updateTabletLight];
    _organPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(57,NSHeight(view.bounds)-39,NSWidth(view.bounds)-525,31)];
    _organPicker.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    _organPicker.font = [NSFont boldSystemFontOfSize:18];
    _organPicker.accessibilityLabel = QOL(@"Select organ");
    _organPicker.target = self; _organPicker.action = @selector(selectOrgan:); [view addSubview:_organPicker];
    _consoleSettings = [[NSView alloc] initWithFrame:NSMakeRect(0,0,700,698)];
    _openOrganButton = button(QOL(@"Open organ…"),NSMakeRect(24,320,150,32),self,@selector(openOrgan:));
    [_consoleSettings addSubview:_openOrganButton];
    [_consoleSettings addSubview:button(QOL(@"Performance…"),NSMakeRect(186,320,150,32),self,@selector(showPerformance:))];
    [_consoleSettings addSubview:button(QOL(@"Silence"),NSMakeRect(348,320,130,32),self,@selector(panic:))];
    NSButton* settingsButton = button(QOL(@"Settings…"),NSMakeRect(NSWidth(view.bounds)-128,11,112,32),self,@selector(showAdvanced:));
    settingsButton.autoresizingMask = NSViewMinXMargin; [view addSubview:settingsButton];
    _midiSetupShortcut = button(QOL(@"MIDI Setup"),NSMakeRect(NSMinX(settingsButton.frame)-154,11,150,32),self,@selector(openMidiSetupFromConsole:));
    _midiSetupShortcut.autoresizingMask = NSViewMinXMargin;
    NSImage* keys = [NSImage imageWithSize:NSMakeSize(20,14) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [NSColor.blackColor set];
        NSFrameRect(NSInsetRect(rect,0,1));
        for (int x = 5; x < 20; x += 5) NSRectFill(NSMakeRect(x,1,1,12));
        for (int x : {5,10}) NSRectFill(NSMakeRect(x-1,6,3,7));
        return YES;
    }];
    [keys setTemplate:YES];
    _midiSetupShortcut.image = keys;
    _midiSetupShortcut.imagePosition = NSImageLeading;
    _midiSetupShortcut.hidden = _hasCompletedMidiSetup;
    [view addSubview:_midiSetupShortcut];
    NSMutableArray* couplers = [NSMutableArray array];
    for (NSString* name in @[QOL(@"Swell to Great"), QOL(@"Great to Pedal")]) {
        NSInteger row = couplers.count;
        constexpr CGFloat couplerHeight = 128, couplerGap = 10;
        CGFloat y = NSMidY(view.bounds)+24+couplerGap/2-row*(couplerHeight+couplerGap);
        CouplerButton* toggle = [[CouplerButton alloc] initWithFrame:NSMakeRect(12,y,106,couplerHeight)];
        toggle.title = name; toggle.target = self; toggle.action = @selector(toggleCoupler:);
        toggle.toolTip = QOL(@"Click to couple. Hold or right-click to adjust the volume of the coupled stops.");
        toggle.showVolume = ^(NSButton* sender){ [owner showCouplerVolume:sender]; };
        toggle.buttonType = NSButtonTypePushOnPushOff;
        toggle.bezelStyle = NSBezelStyleRegularSquare;
        toggle.tag = row == 0 ? SwellToGreat : GreatToPedal;
        toggle.autoresizingMask = NSViewMinYMargin | NSViewMaxYMargin;
        [view addSubview:toggle]; [couplers addObject:toggle];
    }
    _couplerButtons = couplers;
    _scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(126,104,NSWidth(view.bounds)-138,NSHeight(view.bounds)-152)];
    _scroll.hasVerticalScroller = NO; _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; [view addSubview:_scroll];
    _computerKeys = [NSButton checkboxWithTitle:QOL(@"Play with Mac keyboard") target:self action:@selector(computerSettings:)];
    _computerKeys.frame = NSMakeRect(24,536,245,28); _computerKeys.state = _computerEnabled ? NSControlStateValueOn : NSControlStateValueOff; [_consoleSettings addSubview:_computerKeys];
    _computerDivision = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(280,534,180,32)];
    [_computerDivision addItemsWithTitles:@[QOL(@"Lower keyboard"),QOL(@"Upper keyboard"),QOL(@"Pedals")]]; [_computerDivision selectItemAtIndex:_computerDivisionIndex];
    _computerDivision.target = self; _computerDivision.action = @selector(computerSettings:); [_consoleSettings addSubview:_computerDivision];
    _computerOctave = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(470,534,180,32)];
    [_computerOctave addItemsWithTitles:@[@"C2–C3 (36–48)",@"C3–C4 (48–60)",@"C4–C5 (60–72)",@"C5–C6 (72–84)"]]; [_computerOctave selectItemAtIndex:_computerOctaveIndex];
    _computerOctave.target = self; _computerOctave.action = @selector(computerSettings:); [_consoleSettings addSubview:_computerOctave];
    [_consoleSettings addSubview:label(QOL(@"Language"),NSMakeRect(24,155,128,25),15)];
    NSPopUpButton* language = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(160,150,235,32)];
    [language addItemsWithTitles:@[@"English",@"Polski"]];
    [language selectItemAtIndex:QOPolish() ? 1 : 0];
    language.accessibilityLabel = QOL(@"Language");
    language.target = self; language.action = @selector(changeLanguage:);
    [_consoleSettings addSubview:language];
    [_consoleSettings addSubview:button(QOL(@"Wi-Fi organ transfer…"),NSMakeRect(410,151,255,32),self,@selector(showLibraryTransfer:))];
    [_consoleSettings addSubview:label(QOL(@"Drag either arc to adjust    ·    Click the center to switch a stop"),NSMakeRect(24,266,630,23),13)];
    _expressionLabel = label(QOL(@"Volume"),NSMakeRect(NSWidth(view.bounds)-440,NSHeight(view.bounds)-36,100,24),13);
    _expressionLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin; [view addSubview:_expressionLabel];
    _expressionSlider = [ConsoleVolumeSlider sliderWithValue:_savedExpression minValue:0 maxValue:1 target:self action:@selector(manualExpression:)];
    _expressionSlider.frame = NSMakeRect(NSWidth(view.bounds)-336,NSHeight(view.bounds)-46,315,consoleSliderHeight);
    _expressionSlider.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _expressionSlider.continuous = YES;
    _expressionSlider.toolTip = QOL(@"Volume follows the expression pedal. Drag to adjust it manually."); _expressionSlider.accessibilityLabel = QOL(@"Expression level"); [view addSubview:_expressionSlider];
    __weak OrganApp* weakSelf = self;
    _keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp handler:^NSEvent*(NSEvent* event) { return [weakSelf computerEvent:event]; }];
    _divisionSliders = [NSMutableArray array];
    NSMutableArray* volumeLabels = [NSMutableArray array]; NSArray* divisionNames = @[QOL(@"Great"),QOL(@"Swell"),QOL(@"Pedal")];
    NSStackView* volumes = [[NSStackView alloc] initWithFrame:NSMakeRect(16,56,NSWidth(view.bounds)-32,consoleSliderHeight)];
    volumes.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    volumes.distribution = NSStackViewDistributionFillEqually;
    volumes.alignment = NSLayoutAttributeCenterY;
    volumes.spacing = 16; volumes.autoresizingMask = NSViewWidthSizable;
    [view addSubview:volumes];
    for (NSUInteger i=0; i<3; ++i) {
        NSView* group = [[NSView alloc] initWithFrame:NSMakeRect(0,0,300,consoleSliderHeight)];
        [group.heightAnchor constraintEqualToConstant:consoleSliderHeight].active = YES;
        CGFloat titleWidth = QOPolish() ? 70 : 46;
        [group addSubview:label(divisionNames[i],NSMakeRect(0,10,titleWidth,22),14)];
        NSSlider* slider = [ConsoleVolumeSlider sliderWithValue:_configuration.divisionVolumes[i] minValue:0 maxValue:1 target:self action:@selector(divisionVolume:)];
        slider.frame = NSMakeRect(titleWidth+2,0,NSWidth(group.bounds)-titleWidth-48,consoleSliderHeight); slider.tag = NSInteger(i);
        slider.autoresizingMask = NSViewWidthSizable;
        slider.accessibilityLabel = @[QOL(@"Great volume"),QOL(@"Swell volume"),QOL(@"Pedal volume")][i];
        [group addSubview:slider]; [_divisionSliders addObject:slider];
        NSTextField* percent = label(@"",NSMakeRect(NSWidth(group.bounds)-44,10,44,22),14);
        percent.alignment = NSTextAlignmentRight; percent.autoresizingMask = NSViewMinXMargin;
        [group addSubview:percent]; [volumeLabels addObject:percent];
        // Engine order is Great, Swell, Pedal. Display Swell first, as on the console.
        [volumes insertArrangedSubview:group atIndex:i==1 ? 0 : i];
    }
    _divisionVolumeLabels = volumeLabels;
    _registration = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(24,385,160,32)];
    for (int i=1; i<=8; ++i) [_registration addItemWithTitle:[NSString stringWithFormat:QOL(@"Memory %d"),i]];
    _registration.target = self; _registration.action = @selector(memoryChanged:);
    _recallButton = button(QOL(@"Recall"),NSMakeRect(192,385,90,32),self,@selector(recall:));
    [_consoleSettings addSubview:_registration]; [_consoleSettings addSubview:_recallButton];

    NSView* memories = [[NSView alloc] initWithFrame:NSMakeRect((NSWidth(view.bounds)-354)/2,4,354,48)];
    memories.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin; [view addSubview:memories];
    _memoryButtons = [NSMutableArray array];
    for (NSInteger i=0; i<5; ++i) {
        MemoryButton* slot = [[MemoryButton alloc] initWithFrame:NSMakeRect(i*50,0,46,46)];
        slot.title = [NSString stringWithFormat:@"%ld",(long)i+1]; slot.tag = i; slot.bordered = NO;
        slot.target = self; slot.action = @selector(chooseMemory:);
        [memories addSubview:slot]; [_memoryButtons addObject:slot];
    }
    _saveMemory = button(QOL(@"Save"),NSMakeRect(254,7,96,32),self,@selector(armMemorySave:));
    [memories addSubview:_saveMemory];
    _memoryHint = label(QOL(@"Choose a memory to save"), NSMakeRect(20,14,210,24),14);
    [view addSubview:_memoryHint];

    [_consoleSettings addSubview:label(QOL(@"Master volume"),NSMakeRect(24,469,130,25))];
    _volume = [NSSlider sliderWithValue:_master minValue:0 maxValue:1 target:self action:@selector(volume:)];
    _volume.frame = NSMakeRect(160,466,480,28); _volume.accessibilityLabel = QOL(@"Master volume"); [_consoleSettings addSubview:_volume];
    _reverbLabel = label(@"",NSMakeRect(24,430,130,25),13); [_consoleSettings addSubview:_reverbLabel];
    _reverbSlider = [NSSlider sliderWithValue:_configuration.reverb minValue:0 maxValue:1 target:self action:@selector(changeReverb:)];
    _reverbSlider.frame = NSMakeRect(160,427,480,28); _reverbSlider.accessibilityLabel = QOL(@"Global reverb");
    [_consoleSettings addSubview:_reverbSlider]; [self refreshReverb];
    _status = label(QOL(@"Starting…"),NSMakeRect(24,204,635,48),13); _status.maximumNumberOfLines = 2; [_consoleSettings addSubview:_status];
    for (NSView* child in view.subviews) if ([child isKindOfClass:NSControl.class] && child != _organPicker) {
        NSControl* control = (NSControl*)child;
        control.controlSize = NSControlSizeSmall; control.font = [NSFont systemFontOfSize:12];
    }
    for (NSButton* coupler in _couplerButtons) coupler.font = [NSFont boldSystemFontOfSize:12];
    _window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
    if (!previewMode && !restoredFrame) [_window setFrame:(_window.screen ?: NSScreen.mainScreen).visibleFrame display:YES];
    [self rebuildOrganPicker]; [_window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    if (!previewMode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!(self->_window.styleMask & NSWindowStyleMaskFullScreen))
                [self->_window toggleFullScreen:nil];
        });
    }
    if (!previewMode) MIDIClientCreate(CFSTR("Quiet Organ"), midiNotify, &_midi, &_client);
    NSNotificationCenter* workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [workspace addObserver:self selector:@selector(front:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [NSTimer scheduledTimerWithTimeInterval:.05 target:self selector:@selector(learnTick:) userInfo:nil repeats:YES];
    // A transferred folder can supply its organ without machine-specific paths.
    NSString* bundled = [[[NSBundle.mainBundle.bundlePath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Organs/Stiehr-Mockers"] stringByAppendingPathComponent:@"organ.json"];
    if ((!_hasSavedOrgan || (_organPath.length && ![NSFileManager.defaultManager fileExistsAtPath:_organPath])) && [NSFileManager.defaultManager fileExistsAtPath:bundled]) _organPath = bundled;
    if (!previewMode && [NSUserDefaults.standardUserDefaults boolForKey:@"LogPerformanceToReceiver"]) {
        NSDictionary* profile = [NSDictionary dictionaryWithContentsOfFile:[self logProfilePath]];
        [self startLogging:profile];
    }
    [self loadOrgan:_organPath];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--share-organs"])
        dispatch_async(dispatch_get_main_queue(), ^{ [self->_libraryTransfer show]; [self->_libraryTransfer beginSharing]; });
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--settings"])
        dispatch_async(dispatch_get_main_queue(), ^{ [self showAdvanced:nil]; });
}
- (NSString*)connectionDetail {
    return [self connectionDetailInPolish:QOPolish()];
}
- (NSString*)connectionDetailInPolish:(BOOL)polish {
    NSString* status = [_tablet statusTextInPolish:polish];
    if (!_lastError.length) return status;
    return [status stringByAppendingFormat:QOText(@"\nOrgan message: %@",polish),QODiagnostic(_lastError,polish)];
}
- (void)layoutStatusDetail {
    _statusDetail.stringValue = [self connectionDetail];
    CGFloat height = ceil([_statusDetail.cell cellSizeForBounds:NSMakeRect(0,0,280,CGFLOAT_MAX)].height);
    _statusDetail.frame = NSMakeRect(14,12,280,height);
    _statusPopover.contentSize = NSMakeSize(308,height+24);
}
- (void)showConnectionStatus:(id)sender {
    if (_statusPopover.shown) { [_statusPopover close]; return; }
    if (!_statusPopover) {
        _statusPopover = [NSPopover new]; _statusPopover.behavior = NSPopoverBehaviorTransient;
        NSViewController* controller = [NSViewController new];
        controller.view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,308,48)];
        _statusDetail = [NSTextField wrappingLabelWithString:@""];
        [controller.view addSubview:_statusDetail]; _statusPopover.contentViewController = controller;
    }
    [self layoutStatusDetail];
    [_statusPopover showRelativeToRect:_tabletLight.bounds ofView:_tabletLight preferredEdge:NSMinYEdge];
}
- (void)updateTabletLight {
    if (!_tabletLight) return;
    BOOL connected = _tablet.connected;
    BOOL usb=[_tablet.transport isEqual:@"USB"], wifi=[_tablet.transport isEqual:@"Wi-Fi"];
    NSInteger lightState=usb?3:wifi?2:connected?1:0;
    if (!_tabletLight.image || _tabletLight.tag != lightState) {
        _tabletLight.tag = lightState;
        _tabletLight.image = [NSImage imageWithSize:NSMakeSize(30,30) flipped:NO drawingHandler:^BOOL(NSRect rect){
            [(connected ? NSColor.systemGreenColor : NSColor.systemRedColor) setFill];
            [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(rect,1,1)] fill];
            [NSColor.blackColor set];
            NSBezierPath* lines=[NSBezierPath bezierPath];lines.lineWidth=2;lines.lineCapStyle=NSLineCapStyleRound;
            if(wifi){
                for(CGFloat radius : {6.,11.}){
                    [lines moveToPoint:NSMakePoint(15+radius*cos(M_PI/4),10+radius*sin(M_PI/4))];
                    [lines appendBezierPathWithArcWithCenter:NSMakePoint(15,10) radius:radius startAngle:45 endAngle:135];
                }
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(13.5,8.5,3,3)] fill];
            }else if(usb){
                [lines moveToPoint:NSMakePoint(15,7)];[lines lineToPoint:NSMakePoint(15,22)];
                [lines moveToPoint:NSMakePoint(15,12)];[lines lineToPoint:NSMakePoint(10,16)];[lines lineToPoint:NSMakePoint(10,18)];
                [lines moveToPoint:NSMakePoint(15,15)];[lines lineToPoint:NSMakePoint(20,18)];[lines lineToPoint:NSMakePoint(20,20)];
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(13,5,4,4)] fill];
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(8.5,17,3,3)] fill];NSRectFill(NSMakeRect(18.5,19,3,3));
                NSBezierPath* tip=[NSBezierPath bezierPath];[tip moveToPoint:NSMakePoint(15,25)];
                [tip lineToPoint:NSMakePoint(12.5,21)];[tip lineToPoint:NSMakePoint(17.5,21)];[tip closePath];[tip fill];
            }
            [lines stroke];return YES;
        }];
    }
    NSString* detail = [self connectionDetail];
    if (![_tabletLight.toolTip isEqual:detail]) {
        _tabletLight.toolTip = detail;
        [_tabletLight setAccessibilityLabel:detail];
        if (_statusPopover.shown) [self layoutStatusDetail];
    }
}
- (void)tabletSettings:(id)sender {
    NSAlert* panel=[NSAlert new]; panel.messageText=QOL(@"Tablet Remote");
    if (_tablet.running) {
        panel.informativeText=QOL(@"Open Quiet Organ Remote on the tablet. It finds this Mac automatically on the same Wi-Fi network.");
        [panel addButtonWithTitle:QOL(@"Done")]; [panel addButtonWithTitle:QOL(@"Turn Off")];
    } else {
        panel.informativeText=QOL(@"Allow your tablet to control this organ on your local network.");
        [panel addButtonWithTitle:QOL(@"Turn On")]; [panel addButtonWithTitle:QOL(@"Cancel")];
    }
    BOOL wasRunning=_tablet.running;
    [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response){
        if (!wasRunning && response==NSAlertFirstButtonReturn) {
            [self->_tablet start]; [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"AutomaticTabletRemote"];
            dispatch_async(dispatch_get_main_queue(),^{ [self tabletSettings:nil]; });
        } else if (wasRunning && response==NSAlertSecondButtonReturn) {
            [self->_tablet stop]; [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"AutomaticTabletRemote"];
        }
    }];
}
- (NSString*)displayNameForStop:(size_t)i {
    if (QOPolish()) return _polishStopNames[i];
    return _originalStopNames ? str(_organ->stops[i].name) : _englishStopNames[i];
}
- (void)populateVoicePicker {
    if (!_voicePicker || !_organ) return;
    [_voicePicker removeAllItems];
    _voicePicker.menu.autoenablesItems = NO;
    NSArray* divisions = @[QOL(@"Great"), QOL(@"Swell"), QOL(@"Pedal")];
    for (int d : {1,0,2}) {
        NSMenuItem* heading = nil;
        for (size_t i=0; i<_organ->stops.size(); ++i) {
            if (_organ->stops[i].division!=d) continue;
            if (!heading) {
                heading = [[NSMenuItem alloc] initWithTitle:divisions[d] action:nil keyEquivalent:@""];
                heading.enabled=NO; heading.tag=-1; [_voicePicker.menu addItem:heading];
            }
            // Ranks in different divisions may share a name. Address each by its stop index.
            NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:[self displayNameForStop:i] action:nil keyEquivalent:@""];
            item.tag=i; item.indentationLevel=1; [_voicePicker.menu addItem:item];
        }
    }
    [_voicePicker selectItemWithTag:0];
}
- (void)setOriginalStopNames:(BOOL)original {
    if (original==_originalStopNames) return;
    _originalStopNames=original;
    [NSUserDefaults.standardUserDefaults setBool:original forKey:@"TabletUsesOriginalStopNames"];
    if (!_organ) return;
    for (NSButton* tile in _stopButtons) {
        tile.title = [self displayNameForStop:tile.tag];
        tile.accessibilityLabel = tile.toolTip = tile.title;
        tile.needsDisplay = YES;
    }
    for (NSMenuItem* item in _voicePicker.itemArray)
        if (item.tag>=0) item.title = [self displayNameForStop:item.tag];
    [_voicePicker synchronizeTitleAndSelectedItem];
}
- (NSDictionary*)tabletSnapshot {
    if (!_organ || _loading) return @{@"busy":@YES,@"organLoadPercent":@(_organProgress.percent),@"connectionDetail":[self connectionDetailInPolish:NO],@"connectionDetailPl":[self connectionDetailInPolish:YES]};
    NSMutableArray* stops=[NSMutableArray array];
    for (size_t i=0;i<_organ->stops.size();++i) {
        const auto& s=_organ->stops[i];
        [stops addObject:@{@"name":str(s.name),@"englishName":_englishStopNames[i],@"div":@(s.division),@"on":@(((_stops[i/64]>>(i%64))&1)!=0),
            @"level":@(_configuration.sound.levelDb[i]),@"brightness":@(_configuration.sound.brightness[i])}];
    }
    const auto& v=_configuration.divisionVolumes;
    return @{@"connectionDetail":[self connectionDetailInPolish:NO],@"connectionDetailPl":[self connectionDetailInPolish:YES],@"id":str(_organ->id),@"name":str(_organ->name),@"stops":stops,@"busy":@NO,
        @"organChoices":_organChoiceNames ?: @[], @"selectedOrgan":@(_organPicker.indexOfSelectedItem),
        @"organMenuVersion":_organMenuVersion ?: @"",
        @"couplers":@(_configuration.couplers),@"couplerVolumes":[self couplerVolumeSnapshot],@"master":@(_master),@"reverb":@(_configuration.reverb),
        @"volumes":@[@(v[0]),@(v[1]),@(v[2])],@"expression":@(_savedExpression),
        @"memory":@(_registration.indexOfSelectedItem)};
}
- (void)tabletCommand:(NSDictionary*)cmd {
    NSString* action=stringValue(cmd[@"action"]);
    if ([action isEqual:@"stopNames"]) {
        if ([cmd[@"english"] isKindOfClass:NSNumber.class]) [self setOriginalStopNames:![cmd[@"english"] boolValue]];
        return;
    }
    if (!_organ || _loading || ![str(_organ->id) isEqual:cmd[@"id"]]) return;
    if ([action isEqual:@"selectOrgan"]) {
        // Resolve only an item from the same Mac menu the tablet displayed.
        if (![_organMenuVersion isEqual:cmd[@"organMenuVersion"]]) return;
        double choice = numeric(cmd[@"index"], -1);
        if (choice < 0 || choice >= _organPicker.numberOfItems || choice != std::floor(choice)) return;
        NSString* path = [_organPicker itemAtIndex:NSInteger(choice)].representedObject;
        if (path && ![path isEqual:_organPath]) [self loadOrgan:path];
        return;
    }
    double value=numeric(cmd[@"value"],NAN), index=numeric(cmd[@"index"],-1);
    if (!std::isfinite(value) || index < -1 || index>127 || index!=std::floor(index)) return;
    int i=int(index);
    if ([action isEqual:@"stop"] && i>=0 && size_t(i)<_organ->stops.size()) {
        auto stops=_stops; uint64_t bit=uint64_t(1)<<(i%64);
        if (value!=0) stops[i/64]|=bit; else stops[i/64]&=~bit;
        [self selectStops:stops];
    } else if ([action isEqual:@"coupler"] && (i==GreatToPedal || i==SwellToGreat)) {
        if (bool(_configuration.couplers&i)!=(value!=0))
            [self toggleCoupler:_couplerButtons[i==SwellToGreat ? 0 : 1]];
    } else if (([action isEqual:@"level"] || [action isEqual:@"brightness"]) && i>=0 && size_t(i)<_organ->stops.size()) {
        [self setSoundParameter:[action isEqual:@"level"] ? 5 : 6 rank:i value:std::clamp(value,-12.,12.) persist:true];
    } else if ([action isEqual:@"recall"] && i>=0 && i<8) {
        [_registration selectItemAtIndex:i]; [self recall:nil];
    } else if (value>=0 && value<=1) {
        if (i>=0 && i<2 && ([action isEqual:@"couplerVolumeEnabled"] || [action isEqual:@"couplerVolume"])) {
            auto mix = _configuration.couplerVolumes[i];
            if ([action isEqual:@"couplerVolumeEnabled"]) mix.enabled = value != 0;
            else mix.level = value;
            [self setCouplerVolume:mix division:i];
        }
        if ([action isEqual:@"volume"]) { _volume.floatValue=value; [self volume:_volume]; }
        if ([action isEqual:@"reverb"]) { _reverbSlider.floatValue=value; [self changeReverb:_reverbSlider]; }
        if ([action isEqual:@"expression"]) { _expressionSlider.floatValue=value; [self manualExpression:_expressionSlider]; }
        if ([action isEqual:@"division"] && i>=0 && i<3) { _divisionSliders[i].floatValue=value; [self divisionVolume:_divisionSliders[i]]; }
    }
}
- (void)rebuildOrganPicker {
    _organMenuVersion = NSUUID.UUID.UUIDString;
    NSString* practice = @"Practice organ (generated tones)";
    NSMutableArray* canonical = [NSMutableArray arrayWithObject:practice];
    [_organPicker removeAllItems]; [_organPicker addItemWithTitle:QOL(practice)]; _organPicker.lastItem.representedObject = @"";
    for (NSDictionary* entry in _library) {
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:QOL(entry[@"name"]) action:nil keyEquivalent:@""];
        [canonical addObject:entry[@"name"]];
        item.representedObject = entry[@"path"];
        [_organPicker.menu addItem:item];
    }
    _organChoiceNames = [canonical copy];
    for (NSMenuItem* item in _organPicker.itemArray) if ([item.representedObject isEqual:_organPath]) [_organPicker selectItem:item];
}
- (void)syncStopControls {
    [_tablet publish];
    bool busy = _loading;
    [self refreshMemories];
    for (NSButton* toggle in _couplerButtons) {
        toggle.enabled = _organ && !busy;
        toggle.state = (_configuration.couplers & toggle.tag) != 0;
    }
    _tremSource.enabled = !busy && _organ && _organ->hasRecordedTrem;
    _organPicker.enabled = _openOrganButton.enabled = _recallButton.enabled = _onDemandCheckbox.enabled = !busy;
    for (NSButton* stop in _stopButtons) {
        size_t i = size_t(stop.tag);
        stop.state = ((_stops[i / 64] >> (i % 64)) & 1) ? NSControlStateValueOn : NSControlStateValueOff;
        stop.enabled = !busy;
    }
}
- (void)selectOrgan:(id)sender { (void)sender; NSString* path = _organPicker.selectedItem.representedObject; if (path && ![path isEqual:_organPath]) [self loadOrgan:path]; }
- (void)openOrgan:(id)sender {
    (void)sender; if (_loading) return;
    NSOpenPanel* panel = NSOpenPanel.openPanel;
    if (@available(macOS 11.0,*)) panel.allowedContentTypes = @[UTTypeJSON];
    else panel.allowedFileTypes = @[@"json"];
    panel.message = QOL(@"Choose a Quiet Organ manifest. Raw Hauptwerk / GrandOrgue definitions are not supported by this prototype.");
    [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse result) { if (result == NSModalResponseOK) [self loadOrgan:panel.URL.path]; }];
}
- (void)installSamples:(LoadedSamples&)loaded {
    for (auto& [index, sample] : loaded) {
        _sampleBytes += sample.pcm.size() * sizeof(int16_t);
        _organ->samples[index] = std::move(sample);
    }
}
- (void)showOrganLoadingView {
    _organLoadingView = [[NSView alloc] initWithFrame:_scroll.frame];
    _organLoadingView.autoresizingMask = _scroll.autoresizingMask;
    _organProgress = [[OrganProgressRing alloc] initWithFrame:NSMakeRect(0,0,84,84)];
    [_organProgress setAccessibilityElement:YES];
    [_organProgress setAccessibilityRole:NSAccessibilityProgressIndicatorRole];
    [_organProgress setAccessibilityLabel:QOL(@"Loading organ")];
    [_organProgress setAccessibilityValue:@"0%"];

    NSTextField* message = [NSTextField labelWithString:QOL(@"Loading organ")];
    message.font = [NSFont boldSystemFontOfSize:20];
    NSStackView* stack = [NSStackView stackViewWithViews:@[_organProgress,message]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_organLoadingView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [_organProgress.widthAnchor constraintEqualToConstant:84], [_organProgress.heightAnchor constraintEqualToConstant:84],
        [stack.centerXAnchor constraintEqualToAnchor:_organLoadingView.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:_organLoadingView.centerYAnchor]
    ]];
    [_scroll.superview addSubview:_organLoadingView];
    _scroll.hidden = YES;
}
- (void)loadOrgan:(NSString*)path {
    [_couplerPopover close];
    if (_loading) return;
    _loadingStops = false; _choosingMemory = NO;
    _pendingMemory = nil; _recalledCouplers = nil; _pendingTremSource = nil;
    if (_organ) [self save];
    [self cancelMidiSetup:nil]; [self stopAudio];
    _loading = true; _status.stringValue = @""; [self showOrganLoadingView]; [self syncStopControls];
    _sampleBytes = 0;
    _organ.reset(); // Unload before loading another large organ: bounded peak sample RAM.
    _sampleSources.reset();

    NSString* requestedPath = [path copy];
    NSDictionary* savedOrgans = [_organStates copy];
    NSDictionary* defaults = _organDefaults;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        std::shared_ptr<OrganManifest> loaded;
        NSString* failure = nil;
        try {
            auto manifest = std::make_shared<OrganManifest>();
            if (requestedPath.length) {
                *manifest = parseManifest(requestedPath.UTF8String);
                Organ& organ = *manifest->organ;
                NSDictionary* state = dictionaryValue(savedOrgans[str(organ.id)]);
                NSDictionary* prefs = dictionaryValue(state[@"preferences"]);
                organ.onDemand = numeric(prefs[@"loadStopsOnDemand"],numeric(defaults[@"loadStopsOnDemand"],0)) != 0;
                auto progress = [self](int percent) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        self->_organProgress.percent = percent;
                        [self->_organProgress setAccessibilityValue:[NSString stringWithFormat:@"%d%%",percent]];
                        [self->_organProgress setNeedsDisplay:YES];
                        [self->_tablet publish];
                    });
                };
                if (organ.onDemand) {
                    auto enabled = stopsFromIDs(organ,arrayValue(state[@"stops"]));
                    bool recorded = [dictionaryValue(state[@"sound"])[@"recordedTrem"] boolValue];
                    for (auto&& [index,sample] : loadSamples(manifest->sources,missingStopSamples(organ,enabled,recorded),DefaultSampleBudget,progress))
                        organ.samples[index] = std::move(sample);
                } else loadAllSamples(*manifest,DefaultSampleBudget,progress);
            } else manifest->organ = std::make_unique<Organ>(makeDemoOrgan());
            loaded = std::move(manifest);
        } catch (const std::exception& e) { failure = str(e.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_loading = false;
            if (!loaded) {
                self->_organ = std::make_unique<Organ>(makeDemoOrgan()); self->_organPath = @"";
                [self alert:[QOL(@"The organ could not be loaded. The practice organ is available.\n\n") stringByAppendingString:QODiagnostic(failure,QOPolish()) ?: QOL(@"Unknown error")]];
            } else {
                self->_organ = std::move(loaded->organ); self->_organPath = requestedPath;
                if (self->_organ->onDemand)
                    self->_sampleSources = std::make_shared<const std::vector<SampleSource>>(std::move(loaded->sources));
            }
            NSMutableArray* names=[NSMutableArray arrayWithCapacity:self->_organ->stops.size()];
            for (const auto& stop : self->_organ->stops)
                [names addObject:englishStopName(str(stop.name),self->_stopNameCatalog)];
            self->_englishStopNames=[names copy];
            if (QOPolish()) {
                NSMutableArray* polish = [NSMutableArray arrayWithCapacity:names.count];
                for (const auto& stop : self->_organ->stops)
                    [polish addObject:localizedStopName(str(stop.name), self->_polishCatalog, YES)];
                self->_polishStopNames = [polish copy];
            }
            if (loaded && requestedPath.length) {
                NSIndexSet* existing = [self->_library indexesOfObjectsPassingTest:^BOOL(NSDictionary* item, NSUInteger index, BOOL* stop) {
                    (void)index; (void)stop; return [item[@"path"] isEqual:requestedPath];
                }];
                [self->_library removeObjectsAtIndexes:existing];
                [self->_library addObject:@{@"path":requestedPath, @"name":str(self->_organ->name)}];
            }
            for (const auto& sample : self->_organ->samples)
                self->_sampleBytes += sample.pcm.size() * sizeof(int16_t);
            NSDictionary* state = dictionaryValue(self->_organStates[str(self->_organ->id)]);
            NSDictionary* prefs = dictionaryValue(state[@"preferences"]);
            [self applyPreferences:prefs.count ? prefs : defaults];
            if (requestedPath.length && !prefs.count && self->_artwork == StopArtwork::Plain)
                self->_artwork = StopArtwork::Glass;
            self->_restoreExpression = true;
            self->_mixNeedsSave = false;
            self->_preferredRetryAfter = 0;
            [self refreshPreferenceControls];
            self->_configuration.couplers = [state[savedCouplersKey] unsignedIntValue] & CouplerMask;
            self->_stops = state[@"stops"] ? stopsFromIDs(*self->_organ, arrayValue(state[@"stops"])) :
                self->_organPath.length ? std::array<uint64_t,2>{0,0} : std::array<uint64_t,2>{5,0};
            [self->_registration selectItemAtIndex:std::clamp(int(numeric(state[@"memory"],0)),0,7)];
            [self restoreSound:dictionaryValue(state[@"sound"])];
            self->_playingStops = self->_stops; [self rebuildOrganPicker]; [self rebuildStops];
            [self->_organLoadingView removeFromSuperview]; self->_organLoadingView = nil; self->_organProgress = nil;
            self->_scroll.hidden = NO;
            [self syncStopControls];
            self->_midi.dirty.store(true); [self save]; [self tick:nil];
        });
    });
}
- (void)rebuildStops {
    if (!_organ) return;
    _stopButtons = [NSMutableArray array];
    std::array<size_t,3> counts{};
    for (const auto& stop : _organ->stops) if (stop.division < 3) ++counts[stop.division];
    CGFloat width = _scroll.contentSize.width, height = _scroll.contentSize.height;
    if (width < 1 || height < 1) return;
    constexpr CGFloat headingHeight = 23, rowGap = 3, labelHeight = 20;
    constexpr CGFloat outerInset = 4, cardGap = 8, cardPadding = 4;
    const auto groups = std::count_if(counts.begin(),counts.end(),[](size_t n){return n>0;});
    const auto largest = *std::max_element(counts.begin(),counts.end());
    CGFloat availableHeight = height - 2*outerInset - groups*(headingHeight+2*cardPadding) - (groups-1)*cardGap;
    CGFloat cardWidth = width - 2*outerInset;
    CGFloat availableWidth = cardWidth - 2*cardPadding;
    size_t columns = 1, totalRows = 1;
    CGFloat bestDiameter = -1;
    for (size_t c=1; c<=largest; ++c) {
        size_t rows = 0;
        for (size_t n : counts) rows += (n+c-1)/c;
        CGFloat diameter = std::min(availableWidth/c-4, availableHeight/rows-rowGap-labelHeight);
        if (diameter > bestDiameter) { bestDiameter = diameter; columns = c; totalRows = rows; }
    }
    CGFloat rowHeight = availableHeight/totalRows;
    CGFloat pitch = availableWidth/columns;
    NSView* document = [[NSView alloc] initWithFrame:NSMakeRect(0,0,width,height)];
    CGFloat cardTop = height - outerInset;
    document.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    NSArray* names = @[QOL(@"Great"), QOL(@"Swell"), QOL(@"Pedal")];
    // Match the division backgrounds on the tablet console.
    NSArray<NSColor*>* colors = @[
        [NSColor colorWithSRGBRed:172/255. green:207/255. blue:238/255. alpha:1],
        [NSColor colorWithSRGBRed:189/255. green:226/255. blue:209/255. alpha:1],
        [NSColor colorWithSRGBRed:239/255. green:184/255. blue:174/255. alpha:1]
    ];
    for (int d : {1, 0, 2}) {
        if (!counts[d]) continue;
        size_t divisionRows = (counts[d]+columns-1)/columns;
        CGFloat sectionHeight = 2*cardPadding + headingHeight + divisionRows*rowHeight;
        NSView* card = [[NSView alloc] initWithFrame:NSMakeRect(outerInset,cardTop-sectionHeight,cardWidth,sectionHeight)];
        card.wantsLayer = YES;
        card.layer.cornerRadius = 12;
        card.layer.backgroundColor = colors[d].CGColor;
        [document addSubview:card];
        CGFloat rowTop = sectionHeight - cardPadding - headingHeight;
        NSTextField* heading = label(names[d], NSMakeRect(0,rowTop,cardWidth,headingHeight),18);
        heading.font = [NSFont boldSystemFontOfSize:18];
        heading.alignment = NSTextAlignmentCenter;
        [card addSubview:heading];
        size_t row = 0, column = 0;
        // Distribute the remainder across the first rows so short rows stay balanced.

        for (size_t s = 0; s < _organ->stops.size(); ++s) {
            const auto& stop = _organ->stops[s]; if (stop.division != d) continue;
            size_t rowCount = counts[d]/divisionRows + (row < counts[d]%divisionRows);
            CGFloat x = (cardWidth - rowCount * pitch) / 2 + column * pitch + 2;
            StopButton* b = [[StopButton alloc] initWithFrame:NSMakeRect(x,rowTop-(row+1)*rowHeight+rowGap,pitch-4,rowHeight-rowGap)];
            b.title = [self displayNameForStop:s]; b.accessibilityLabel = b.toolTip = b.title; b.target = self; b.action = @selector(toggleStop:);
            b.buttonType = NSButtonTypePushOnPushOff; b.bezelStyle = NSBezelStyleRegularSquare;
            b.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium]; b.tag = NSInteger(s);
            b.levelDb = _configuration.sound.levelDb[s]; b.brightnessDb = _configuration.sound.brightness[s];
            __weak OrganApp* owner = self;
            b.adjust = ^(NSInteger axis,float value,bool finished) {
                [owner setSoundParameter:axis rank:s value:value persist:finished];
            };
            b.state = ((_stops[s/64] >> (s%64)) & 1) ? NSControlStateValueOn : NSControlStateValueOff;
            if (_artwork == StopArtwork::Glass) {
                NSString* art = glassArtworkName(str(stop.name),_artCatalog) ?: @"glass_principal";
                b.glassLens = [NSImage imageNamed:art];
            } else if (_artwork == StopArtwork::Supplied) {
                if (!stop.imageOff.empty()) b.image = [[NSImage alloc] initWithContentsOfFile:str(stop.imageOff)];
                if (!stop.imageOn.empty()) b.alternateImage = [[NSImage alloc] initWithContentsOfFile:str(stop.imageOn)];
            }
            [card addSubview:b]; [_stopButtons addObject:b];
            if (++column == rowCount) { ++row; column = 0; }
        }
        cardTop -= sectionHeight + cardGap;
    }
    _scroll.documentView = document;
    [self syncStopControls];
}
- (void)windowDidResize:(NSNotification*)notification {
    if (notification.object == _window && _organ && _scroll && !_window.inLiveResize) [self rebuildStops];
}
- (void)windowDidEndLiveResize:(NSNotification*)notification {
    if (notification.object == _window && _organ) [self rebuildStops];
}
- (void)toggleCoupler:(NSButton*)sender {
    if (!_organ || _loading) return;
    _configuration.couplers ^= sender.tag;
    [self sendStops]; [self syncStopControls]; [self save];
}
static NSString* coupledLevelName(NSInteger division) {
    return division == 0 ? QOL(@"Great volume on pedal keys") : QOL(@"Swell volume on Great keys");
}
- (void)refreshCouplerVolume {
    if (!_couplerVolumeSwitch) return;
    NSInteger division = _couplerVolumeSwitch.tag;
    const auto& mix = _configuration.couplerVolumes[division];
    float level = mix.enabled ? mix.level : _configuration.divisionVolumes[division];
    _couplerVolumeSwitch.state = mix.enabled;
    _couplerVolumeSlider.enabled = mix.enabled;
    _couplerVolumeSlider.floatValue = level;
    _couplerVolumeLabel.stringValue = [NSString stringWithFormat:@"%@   %.0f%%",coupledLevelName(division),100*level];
}
- (void)setCouplerVolume:(CouplerVolume)mix division:(NSInteger)d {
    if (!_organ || _loading || d<0 || d>=2) return;
    _configuration.couplerVolumes[d] = mix;
    if (_unit) {
        Event event; event.type = EventType::CouplerVolume; event.a = d; event.b = mix.enabled; event.value = mix.level;
        _engine->push(event);
    }
    [self refreshCouplerVolume]; [self mixChanged];
}
- (void)changeCouplerVolume:(NSControl*)sender {
    NSInteger d = sender.tag;
    auto mix = _configuration.couplerVolumes[d];
    if (sender == _couplerVolumeSwitch) mix.enabled = _couplerVolumeSwitch.state == NSControlStateValueOn;
    else mix.level = sender.floatValue;
    [self setCouplerVolume:mix division:d];
}
- (void)showCouplerVolume:(NSButton*)button {
    if (!_organ || _loading) return;
    [_couplerPopover close];
    NSInteger d = button.tag == GreatToPedal ? 0 : 1;
    NSString* option = d == 0 ? QOL(@"Set Great volume separately for pedal keys") : QOL(@"Set Swell volume separately for Great keys");
    _couplerVolumeSwitch = [NSButton checkboxWithTitle:option target:self action:@selector(changeCouplerVolume:)];
    CGFloat width = std::max(CGFloat(285),ceil(_couplerVolumeSwitch.fittingSize.width)+4);
    NSViewController* controller = [NSViewController new];
    NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,width+32,136)];
    controller.view = view;
    NSTextField* heading = label(button.title,NSMakeRect(16,100,width,22),16);
    heading.font = [NSFont boldSystemFontOfSize:16]; [view addSubview:heading];
    _couplerVolumeSwitch.frame = NSMakeRect(16,72,width,24); _couplerVolumeSwitch.tag = d;
    [view addSubview:_couplerVolumeSwitch];
    _couplerVolumeLabel = label(@"",NSMakeRect(16,41,width,20),14); [view addSubview:_couplerVolumeLabel];
    _couplerVolumeSlider = [NSSlider sliderWithValue:1 minValue:0 maxValue:1 target:self action:@selector(changeCouplerVolume:)];
    _couplerVolumeSlider.frame = NSMakeRect(16,12,width,24); _couplerVolumeSlider.continuous = YES;
    _couplerVolumeSlider.accessibilityLabel = coupledLevelName(d); _couplerVolumeSlider.tag = d;
    [view addSubview:_couplerVolumeSlider]; [self refreshCouplerVolume];
    _couplerPopover = [NSPopover new]; _couplerPopover.behavior = NSPopoverBehaviorTransient;
    _couplerPopover.contentViewController = controller;
    [_couplerPopover showRelativeToRect:button.bounds ofView:button preferredEdge:NSMaxXEdge];
}
- (void)sendStops {
    Event event; event.type = EventType::Stops; event.stops = _playingStops; event.couplers = _configuration.couplers;
    _stopsPending = !_engine->push(event);
}
- (void)commitStops:(const std::array<uint64_t, 2>&)stops {
    _playingStops = stops;
    if (_recalledCouplers) {
        _configuration.couplers = _recalledCouplers.unsignedIntValue & CouplerMask;
        _recalledCouplers = nil;
    }
    if (_pendingTremSource) {
        [self setSoundParameter:7 rank:0 value:_pendingTremSource.floatValue persist:false];
        _pendingTremSource = nil;
    }
    if (_pendingMemory) {
        NSDictionary* memory = _pendingMemory; _pendingMemory = nil;
        [self restoreMemory:memory];
        if (_loading) return;
    }
    [self sendStops];
    [self syncStopControls];
    [self save];
}
- (void)selectStops:(const std::array<uint64_t, 2>&)selection {
    _stops = selection;
    auto sources = _sampleSources;
    bool recorded = _pendingTremSource ? _pendingTremSource.boolValue : _configuration.sound.recordedTrem;
    if (_pendingMemory) recorded = [dictionaryValue(_pendingMemory[@"sound"])[@"recordedTrem"] boolValue];
    auto ready = _stops;
    std::vector<size_t> missing;
    size_t loadingIndex = 0;
    if (sources) for (size_t i = 0; i < _organ->stops.size(); ++i) {
        const uint64_t bit = uint64_t(1) << (i % 64);
        if (!(ready[i/64] & bit)) continue;
        if ((_playingStops[i/64] & bit) && recorded == _configuration.sound.recordedTrem) continue;
        std::array<uint64_t,2> one{};
        one[i/64] = bit;
        auto needed = missingStopSamples(*_organ, one, recorded);
        if (needed.empty()) continue;
        ready[i/64] &= ~bit;
        if (missing.empty()) { missing = std::move(needed); loadingIndex = i; }
    }
    if (missing.empty()) { [self commitStops:_stops]; return; }

    _playingStops = ready;
    [self sendStops]; [self syncStopControls];
    if (_loadingStops) return;
    _loadingStops = true;
    const auto remaining = DefaultSampleBudget - _sampleBytes;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::shared_ptr<LoadedSamples> loaded;
        NSString* failure = nil;
        try { loaded = std::make_shared<LoadedSamples>(loadSamples(*sources, missing, remaining)); }
        catch (const std::exception& e) { failure = str(e.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{
            // An organ switch invalidates work for the old sample bank.
            if (sources != self->_sampleSources) return;
            self->_loadingStops = false;
            if (loaded) {
                [self installSamples:*loaded];
            } else {
                const uint64_t bit = uint64_t(1) << (loadingIndex % 64);
                if (self->_stops[loadingIndex/64] & bit) {
                    self->_stops[loadingIndex/64] &= ~bit;
                    if (self->_pendingTremSource || self->_pendingMemory) {
                        self->_pendingMemory = nil; self->_recalledCouplers = nil; self->_pendingTremSource = nil;
                        [self refreshSound:nil];
                    }
                    [self alert:[NSString stringWithFormat:QOL(@"%@ could not be loaded.\n\n%@"),
                        [self displayNameForStop:loadingIndex], QODiagnostic(failure,QOPolish()) ?: QOL(@"Unknown error")]];
                }
            }
            [self selectStops:self->_stops];
            [self tick:nil];
        });
    });
}
- (void)toggleStop:(NSButton*)sender {
    if (!_organ || _loading) return;
    auto stops = _stops;
    size_t i = size_t(sender.tag);
    stops[i / 64] ^= uint64_t(1) << (i % 64);
    [self selectStops:stops];
}
- (void)refreshReverb {
    _reverbSlider.floatValue = _configuration.reverb;
    _reverbLabel.stringValue = [NSString stringWithFormat:QOL(@"Reverb %.0f%%"),100*_configuration.reverb];
}
- (void)changeReverb:(NSSlider*)sender {
    _configuration.reverb = sender.floatValue;
    Event event; event.type = EventType::Reverb; event.value = _configuration.reverb;
    _engine->push(event); [self refreshReverb]; [self mixChanged];
}
- (void)volume:(NSSlider*)sender { _master = sender.floatValue; Event e; e.type = EventType::Master; e.value = _master; _engine->push(e); [self mixChanged]; }
- (void)divisionVolume:(NSSlider*)sender {
    size_t division = size_t(sender.tag); if (division >= 3) return;
    _configuration.divisionVolumes[division] = sender.floatValue;
    [self refreshCouplerVolume];
    _divisionVolumeLabels[division].stringValue = [NSString stringWithFormat:@"%.0f%%",sender.floatValue*100];
    Event e; e.type = EventType::DivisionVolume; e.a = uint8_t(division); e.value = sender.floatValue;
    _engine->push(e); [self mixChanged];
}
- (void)manualExpression:(NSSlider*)sender {
    [self captureExpression]; _savedExpression = sender.floatValue; Event e; e.type = EventType::Expression; e.value = _savedExpression; _engine->push(e);
    [self expressionChanged];
}
- (void)expressionChanged {
    _expressionSlider.floatValue = _savedExpression;
    _expressionLabel.stringValue = [NSString stringWithFormat:QOL(@"Volume %.0f%%"),100*_savedExpression];
    [self mixChanged];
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
    Event e; e.type = EventType::ComputerKey; e.a = note; e.b = uint8_t(_computerDivisionIndex); e.value = 1; e.inputHostTime = mach_absolute_time(); _engine->push(e); return nil;
}
- (void)windowDidResignKey:(NSNotification*)notification { if (notification.object == _window) [self clearComputerKeys]; }
- (void)applicationDidResignActive:(NSNotification*)notification { (void)notification; [self clearComputerKeys]; }
- (void)panic:(id)sender { (void)sender; [self clearComputerKeys]; _engine->push(Event{}); }
- (void)refreshMemories {
    NSDictionary* saved = _organ ? dictionaryValue(dictionaryValue(_organStates[str(_organ->id)])[@"registrations"]) : nil;
    _saveMemory.enabled = _organ && !_loading;
    _saveMemory.title = _choosingMemory ? QOL(@"Cancel") : QOL(@"Save");
    _memoryHint.stringValue = _choosingMemory ? QOL(@"Choose a memory to save") : QOL(@"Memory");
    for (MemoryButton* slot in _memoryButtons) {
        slot.enabled = _saveMemory.enabled;
        slot.occupied = saved[[@(slot.tag) stringValue]] != nil;
        slot.selectedMemory = _registration.indexOfSelectedItem == slot.tag;
        slot.choosingDestination = _choosingMemory;
        slot.accessibilityLabel = [NSString stringWithFormat:QOL(@"Memory %@, %@%@"),slot.title,
            slot.occupied ? QOL(@"saved") : QOL(@"empty"),_choosingMemory ? QOL(@", save here") : @""];
        slot.toolTip = slot.accessibilityLabel;
        slot.needsDisplay = YES;
    }
}
- (void)armMemorySave:(id)sender {
    (void)sender; if (!_organ || _loading) return;
    _choosingMemory = !_choosingMemory;
    [self refreshMemories];
}
- (void)chooseMemory:(MemoryButton*)slot {
    if (!_organ || _loading) return;
    [_registration selectItemAtIndex:slot.tag];
    if (_choosingMemory) {
        _choosingMemory = NO;
        [self saveRegistration:nil];
    } else if (slot.occupied) [self recall:nil];
    else [self save];
    [self refreshMemories];
}
- (void)memoryChanged:(id)sender { (void)sender; [self refreshMemories]; [self save]; }
- (void)saveRegistration:(id)sender {
    (void)sender; if (!_organ) return;
    [self captureExpression];
    NSMutableDictionary* state = [self currentState]; NSMutableDictionary* memories = [dictionaryValue(state[@"registrations"]) mutableCopy];
    memories[[NSString stringWithFormat:@"%ld", (long)_registration.indexOfSelectedItem]] = @{@"stops":[self enabledStopIDs], savedCouplersKey:@(_configuration.couplers), @"sound":[self soundSnapshot], @"preferences":[self preferences]};
    state[@"registrations"] = memories; [self save];
}
- (void)recall:(id)sender {
    (void)sender; if (!_organ || _loading) return;
    id ids = dictionaryValue([self currentState][@"registrations"])[[NSString stringWithFormat:@"%ld", (long)_registration.indexOfSelectedItem]];
    if ([ids isKindOfClass:NSDictionary.class]) {
        _pendingMemory = ids;
        ids = ids[@"stops"];
    }
    if (![ids isKindOfClass:NSArray.class]) { _pendingMemory = nil; [self alert:QOL(@"This memory is empty. Click Save and choose a memory circle first.")]; return; }
    _recalledCouplers = @([_pendingMemory[savedCouplersKey] unsignedIntValue] & CouplerMask);
    [self selectStops:stopsFromIDs(*_organ, ids)];
}
- (void)restoreMemory:(NSDictionary*)memory {
    NSDictionary* preferences = dictionaryValue(memory[@"preferences"]);
    bool reload = _loadOnDemand != (numeric(preferences[@"loadStopsOnDemand"],0) != 0) && _organPath.length;
    NSDictionary* previous = [self preferences];
    bool restartAudio = reload;
    for (NSString* key in @[@"preferredOutputUID", @"bufferFrames", @"routes", @"expression"])
        restartAudio |= ![previous[key] isEqual:preferences[key]];
    if (restartAudio) [self stopAudio];
    if (_computerDivisionIndex != [preferences[@"computerDivision"] integerValue] ||
        _computerOctaveIndex != [preferences[@"computerOctave"] integerValue] ||
        _computerEnabled != [preferences[@"computerKeys"] boolValue]) [self clearComputerKeys];
    auto previousSound = _configuration.sound;
    [self applyPreferences:preferences];
    _lastReportedExpression = _engine->expressionLevel();
    [self restoreSound:dictionaryValue(memory[@"sound"])];
    if (!restartAudio && _unit) {
        auto send = [&](EventType type, int parameter, int rank, float value) {
            Event event; event.type = type; event.a = parameter; event.b = rank; event.value = value;
            if (!_engine->push(event)) restartAudio = true;
        };
        send(EventType::Reverb,0,0,_configuration.reverb);
        send(EventType::Master,0,0,_master);
        send(EventType::Expression,0,0,_savedExpression);
        for (int i=0; i<3; ++i) send(EventType::DivisionVolume,i,0,_configuration.divisionVolumes[i]);
        for (int i=0; i<2; ++i) {
            const auto& mix = _configuration.couplerVolumes[i];
            send(EventType::CouplerVolume,i,mix.enabled,mix.level);
        }
        const auto& sound = _configuration.sound;
        send(EventType::Sound,0,0,sound.adaptiveRelease);
        send(EventType::Sound,1,0,sound.wind);
        send(EventType::Sound,2,0,sound.tremDepth);
        send(EventType::Sound,3,0,sound.tremRate);
        send(EventType::Sound,4,0,sound.swell);
        send(EventType::Sound,7,0,sound.recordedTrem);
        for (size_t i=0; i<_organ->stops.size(); ++i) {
            if (previousSound.levelDb[i] != sound.levelDb[i]) send(EventType::Sound,5,i,sound.levelDb[i]);
            if (previousSound.brightness[i] != sound.brightness[i]) send(EventType::Sound,6,i,sound.brightness[i]);
        }
        if (restartAudio) [self stopAudio];
    }
    if (!_unit) _restoreExpression = true;
    [self refreshPreferenceControls];
    _preferredRetryAfter = 0;
    if (reload) [self loadOrgan:_organPath];
    else { [self rebuildStops]; [self tick:nil]; }
}
- (void)refreshPreferenceControls {
    [self refreshCouplerVolume];
    [self refreshReverb];
    _volume.floatValue = _master; _expressionSlider.floatValue = _savedExpression;
    _expressionLabel.stringValue = [NSString stringWithFormat:QOL(@"Volume %.0f%%"),100*_savedExpression];
    for (NSUInteger i=0; i<_divisionSliders.count; ++i) {
        _divisionSliders[i].floatValue = _configuration.divisionVolumes[i];
        _divisionVolumeLabels[i].stringValue = [NSString stringWithFormat:@"%.0f%%",100*_configuration.divisionVolumes[i]];
    }
    _computerKeys.state = _computerEnabled; [_computerDivision selectItemAtIndex:_computerDivisionIndex];
    [_computerOctave selectItemAtIndex:_computerOctaveIndex];
    [_artworkPicker selectItemAtIndex:int(_artwork)];
    [_bufferPicker selectItemAtIndex:_requestedFrames==256 ? 1 : _requestedFrames==512 ? 2 : 0];
    for (NSUInteger i=0; i<_targetNotes.count; ++i) _targetNotes[i].integerValue = _configuration.routes[i].targetLow;
    if (_advanced) [self refreshAdvancedControls];
}
- (void)stopAudio {
    [self clearComputerKeys];
    _midi.accepting.store(false);
    if (_unit) { AudioOutputUnitStop(_unit); AudioUnitUninitialize(_unit); AudioComponentInstanceDispose(_unit); _unit = nullptr; }
    if (_bufferDevice) {
        UInt32 current = 0;
        AudioObjectPropertyAddress address{kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        if (property(_bufferDevice,address.mSelector,&current,sizeof(current)) && current == _appliedFrames)
            AudioObjectSetPropertyData(_bufferDevice,&address,0,nullptr,sizeof(_originalFrames),&_originalFrames);
        _bufferDevice = 0;
    }
    _device = 0; _stalled = 0;
    _audio.outputLeadUs.store(-1, std::memory_order_relaxed);
    _audio.noteLatencyUs.store(-1, std::memory_order_relaxed);
    _audio.renderFrames.store(0, std::memory_order_relaxed);
}
- (BOOL)startOutput:(const OutputDevice&)device {
    [self stopAudio];
    if (!_organ) return NO;
    try {
        _engine->configure(_organ.get(), _configuration, device.rate, _playingStops, _master);
        if (_restoreExpression) { Event ex; ex.type = EventType::Expression; ex.value = _savedExpression; _engine->push(ex); }
        auto check = [](OSStatus result) { if (result != noErr) throw std::runtime_error("Core Audio error " + std::to_string(result)); };
        AudioComponentDescription desc{kAudioUnitType_Output,kAudioUnitSubType_HALOutput,kAudioUnitManufacturer_Apple,0,0};
        AudioComponent component = AudioComponentFindNext(nullptr,&desc); if (!component) throw std::runtime_error("No HAL output unit");
        check(AudioComponentInstanceNew(component,&_unit));
        AudioDeviceID id = device.handle;
        if (_requestedFrames) {
            UInt32 current = 0;
            AudioObjectPropertyAddress address{kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
            if (property(id,address.mSelector,&current,sizeof(current)) && current != _requestedFrames) {
                if (AudioObjectSetPropertyData(id,&address,0,nullptr,sizeof(_requestedFrames),&_requestedFrames)==noErr) {
                    _originalFrames=current; _appliedFrames=_requestedFrames; _bufferDevice=id;
                } else _lastError = @"Buffer request declined. Using the device’s current size.";
            }
        }
        check(AudioUnitSetProperty(_unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&id,sizeof(id)));
        AudioStreamBasicDescription format{}; format.mSampleRate = device.rate; format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
        format.mBytesPerPacket = format.mBytesPerFrame = sizeof(float); format.mFramesPerPacket = 1; format.mChannelsPerFrame = 2; format.mBitsPerChannel = 32;
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,sizeof(format)));
        UInt32 maximum = 4096;
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&maximum,sizeof(maximum)));
        AURenderCallbackStruct callback{audioRender,&_audio};
        check(AudioUnitSetProperty(_unit,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&callback,sizeof(callback)));
        mach_timebase_info_data_t timebase{};
        _audio.ticksPerFrame = mach_timebase_info(&timebase) == KERN_SUCCESS && timebase.numer && device.rate > 0
            ? 1e9 * timebase.denom / (timebase.numer * device.rate) : 0;
        _audio.usPerTick = timebase.denom ? double(timebase.numer) / timebase.denom / 1000.0 : 0;
        check(AudioUnitInitialize(_unit)); check(AudioOutputUnitStart(_unit));
        _stopsPending = false;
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
    [self updateTabletLight];
    (void)sender; if (_sleeping || _loading || !_organ) return;
    if (_mixNeedsSave) [self save];
    if (previewMode) { _status.stringValue = QOL(@"Preview · MIDI and audio hardware disabled"); return; }
    if (_midi.dirty.exchange(false)) [self reconnectMidi];
    auto devices = outputDevices();
    auto now = NSDate.timeIntervalSinceReferenceDate;
    auto selected = chooseOutput(devices, now < _preferredRetryAfter ? "" : _preferredUID.UTF8String);
    const OutputDevice* chosen = nullptr; for (const auto& d : devices) if (d.handle == selected) chosen = &d;
    uint64_t callbacks = _audio.callbacks.load();
    if (_unit && callbacks == _lastCallbacks) ++_stalled; else _stalled = 0; _lastCallbacks = callbacks;
    if (!chosen) { [self stopAudio]; _status.stringValue = QOL(@"Waiting for an audio output…"); return; }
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
    if (_unit && _stopsPending) [self sendStops];
    NSString* name = deviceString(_device,kAudioObjectPropertyName);
    BOOL fallback = _preferredUID.length && chosen->uid != std::string(_preferredUID.UTF8String);
    _status.stringValue = _unit ? [NSString stringWithFormat:QOL(@"%@%@ · %lu MIDI source(s) · %u voices%@"), name,
        fallback ? QOL(@" (built-in fallback)") : @"", (unsigned long)_sources.size(), _engine->activeVoices(), _lastError.length ? [@"\n" stringByAppendingString:QODiagnostic(_lastError,QOPolish())] : @""]
        : [NSString stringWithFormat:QOL(@"Reconnecting audio… %@"),QODiagnostic(_lastError,QOPolish()) ?: @""];
    if (_diagnostics) {
        _diagnostics.stringValue = [NSString stringWithFormat:QOL(@"Samples: %.2f GiB   Voices: %u / %u   Dropped events: %u\nClipped frames: %u   Voice steals: %u   Output: %.0f Hz"),
            _sampleBytes / bytesPerGiB,_engine->activeVoices(),_configuration.voiceLimit,_engine->droppedEvents(),_engine->clippedSamples(),_engine->stolenVoices(),_rate];
    }
}
- (void)willSleep:(id)sender { (void)sender; _sleeping = true; [self save]; [self cancelMidiSetup:nil]; [self stopAudio]; }
- (void)didWake:(id)sender { (void)sender; _sleeping = false; _preferredRetryAfter = 0; _midi.dirty.store(true); [self tick:nil]; [self front:nil]; }
- (void)front:(id)sender { (void)sender; [_window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)app { (void)app; return YES; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    (void)sender; [_libraryTransfer stop]; [_performanceLog stop]; [self save]; [self stopAudio]; if (_port) MIDIPortDispose(_port); if (_client) MIDIClientDispose(_client);
    _port = _client = 0; return NSTerminateNow;
}
- (void)updatePerformance:(NSTimer*)timer {
    (void)timer;
    task_vm_info_data_t vm{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    bool hasFootprint = task_info(mach_task_self(), TASK_VM_INFO,
        reinterpret_cast<task_info_t>(&vm), &count) == KERN_SUCCESS && count >= TASK_VM_INFO_REV1_COUNT;
    if (hasFootprint) _peakFootprint = std::max(_peakFootprint, uint64_t(vm.phys_footprint));
    xsw_usage swap{};
    size_t size = sizeof(swap);
    bool haveSwap = sysctlbyname("vm.swapusage", &swap, &size, nullptr, 0) == 0;
    NSString* swapUsed = haveSwap ? memorySize(swap.xsu_used) : QOL(@"Unavailable");
    _memoryStats.stringValue = [NSString stringWithFormat:
        QOL(@"Decoded samples  %@  ·  Installed RAM  %@\nApp memory footprint  %@  ·  Sampled peak  %@\nSystem swap used  %@"),
        _loading ? QOL(@"Loading…") : memorySize(_sampleBytes), memorySize(NSProcessInfo.processInfo.physicalMemory),
        hasFootprint ? memorySize(vm.phys_footprint) : QOL(@"Unavailable"),
        _peakFootprint ? memorySize(_peakFootprint) : @"—", swapUsed];

    _cpuStats.stringValue = [NSString stringWithFormat:QOL(@"%@\nThermal state  %@"), _cpuUsage.sample(), QOL(thermalState())];

    uint32_t intervalLoad = _audio.peakLoad.exchange(0, std::memory_order_relaxed);
    _peakLoad = std::max(_peakLoad, intervalLoad);
    uint32_t intervalVoices = _audio.peakVoices.exchange(0, std::memory_order_relaxed);
    uint32_t intervalOver = _audio.overBudget.exchange(0, std::memory_order_relaxed);
    _peakVoices = std::max(_peakVoices, intervalVoices);
    _overBudget += intervalOver;
    uint32_t frames = _audio.renderFrames.load(std::memory_order_relaxed);
    NSString* format = _unit && frames
        ? [NSString stringWithFormat:QOL(@"%.0f Hz  ·  %u frames in last buffer  ·  %.2f ms buffer time"), _rate, frames, 1000.0 * frames / _rate]
        : _loading ? QOL(@"Loading samples…") : QOL(@"Waiting for audio rendering…");
    NSString* recent = intervalLoad ? [NSString stringWithFormat:@"%.2f%%", intervalLoad / 100.0] : @"—";
    NSString* peak = _peakLoad ? [NSString stringWithFormat:@"%.2f%%", _peakLoad / 100.0] : @"—";
    _renderStats.stringValue = [NSString stringWithFormat:
        QOL(@"%@\nRender peak  %@ this update  ·  %@ since reset\nOver-budget renders  %llu  (render exceeded its buffer time)"),
        format, recent, peak, (unsigned long long)_overBudget];

    auto milliseconds = [](int64_t us, NSString* empty) {
        return us < 0 ? empty : [NSString stringWithFormat:@"%.2f ms", us / 1000.0];
    };
    _latencyStats.stringValue = [NSString stringWithFormat:QOL(@"Last note input to scheduled output  %@\nRender callback to scheduled output  %@"),
        milliseconds(_audio.noteLatencyUs.load(std::memory_order_relaxed), @"—"),
        milliseconds(_audio.outputLeadUs.load(std::memory_order_relaxed), @"—")];
    float samplePeak = _engine->takeOutputPeak();
    _heldPeak = std::max(_heldPeak,samplePeak);
    auto db = [](float value) { return value>0 ? [NSString stringWithFormat:@"%+.1f",20*std::log10(value)] : @"−∞"; };
    _voiceStats.stringValue = [NSString stringWithFormat:
        QOL(@"Mix peak  %@ dBFS  ·  %@ since reset\nVoices  %u / %u  ·  Peak  %u\nDropped events  %u  ·  Voice steals  %u  ·  Clipped frames  %u"),
        db(samplePeak),db(_heldPeak),_unit ? _engine->activeVoices() : 0, _configuration.voiceLimit, _peakVoices,
        _engine->droppedEvents() - _initialDropped, _engine->stolenVoices() - _initialStolen,
        _engine->clippedSamples() - _initialClipped];
    if (_performanceLog && timer) {
        id missing = NSNull.null;
        [_performanceLog record:@{@"time":@(NSDate.date.timeIntervalSince1970),
            @"appVersion":[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"",
            @"build":[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"",
            @"organ":_organ ? str(_organ->id) : @"", @"loading":@(_loading || _loadingStops),
            @"audioRunning":@(_unit != nullptr), @"rateHz":@(_unit ? _rate : 0), @"bufferFrames":@(frames),
            @"callbacksTotal":@(_audio.callbacks.load(std::memory_order_relaxed)),
            @"renderPeakPct":@(intervalLoad / 100.0), @"overBudget":@(intervalOver),
            @"peakVoices":@(intervalVoices), @"voices":@(_engine->activeVoices()), @"voiceLimit":@(_configuration.voiceLimit),
            @"droppedTotal":@(_engine->droppedEvents()), @"stolenTotal":@(_engine->stolenVoices()),
            @"clippedTotal":@(_engine->clippedSamples()), @"outputPeakLinear":@(samplePeak),
            @"enabledStops":@(__builtin_popcountll(_playingStops[0])+__builtin_popcountll(_playingStops[1])),
            @"lastNoteLatencyUs":@(_audio.noteLatencyUs.load()), @"outputLeadUs":@(_audio.outputLeadUs.load()),
            @"appCpuPct":_cpuUsage.appPercent >= 0 ? @(_cpuUsage.appPercent) : missing,
            @"systemCpuPct":_cpuUsage.systemPercent >= 0 ? @(_cpuUsage.systemPercent) : missing,
            @"thermal":thermalState(), @"sampleBytes":@(_sampleBytes), @"footprintBytes":hasFootprint ? @(vm.phys_footprint) : missing,
            @"swapBytes":haveSwap ? @(swap.xsu_used) : missing}];
        _logStatus.stringValue = _performanceLog.status;
    }
}
- (void)resetPerformance:(id)sender {
    (void)sender;
    if (!_performanceLog) {
        _audio.peakLoad.exchange(0); _audio.peakVoices.exchange(0); _audio.overBudget.exchange(0);
        _audio.noteLatencyUs.store(-1); _audio.outputLeadUs.store(-1); _engine->takeOutputPeak();
        _cpuUsage = {};
    }
    _heldPeak = 0;
    _peakLoad = _peakVoices = 0;
    _peakFootprint = _overBudget = 0;
    _initialDropped = _engine->droppedEvents();
    _initialStolen = _engine->stolenVoices();
    _initialClipped = _engine->clippedSamples();
    if (!_performanceLog) [self updatePerformance:nil];
}
- (NSString*)logProfilePath {
    return [[_settingsPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Performance receiver.plist"];
}
- (void)startPerformanceTimer {
    if (_performanceTimer) return;
    _audio.measure.store(true, std::memory_order_relaxed);
    _performanceTimer = [NSTimer timerWithTimeInterval:1 target:self selector:@selector(updatePerformance:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_performanceTimer forMode:NSRunLoopCommonModes];
}
- (void)startLogging:(NSDictionary*)profile {
    _performanceLog = [[PerformanceLog alloc] initWithProfile:profile directory:[_settingsPath stringByDeletingLastPathComponent]];
    if (!_performanceLog) return;
    [self startPerformanceTimer];
    _logToggle.title = QOL(@"Stop Wi-Fi logging");
    _logStatus.stringValue = _performanceLog.status;
}
- (void)toggleLogging:(id)sender {
    if (_performanceLog) {
        [_performanceLog stop]; _performanceLog = nil;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"LogPerformanceToReceiver"];
        _logToggle.title = QOL(@"Start Wi-Fi logging…"); _logStatus.stringValue = QOL(@"Off");
        return;
    }
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.allowedFileTypes = @[@"qoperf"];
    panel.message = QOL(@"Choose the pairing file from the Mac that will receive performance logs.");
    panel.directoryURL = [NSBundle.mainBundle.bundleURL URLByDeletingLastPathComponent];
    [panel beginSheetModalForWindow:_performance completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSDictionary* profile = [NSDictionary dictionaryWithContentsOfURL:panel.URL];
        if (![PerformanceLog validProfile:profile]) { [self alert:QOL(@"This pairing file is invalid.")]; return; }
        NSString* path = [self logProfilePath];
        [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if (![profile writeToFile:path atomically:YES]) { [self alert:QOL(@"The performance pairing could not be saved.")]; return; }
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:path error:nil];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"LogPerformanceToReceiver"];
        [self startLogging:profile];
    }];
}
- (void)showPerformance:(id)sender {
    (void)sender;
    if (!_performance) {
        _performance = [[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,610,555)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        _performance.title = QOL(@"Quiet Organ · Performance");
        _performance.releasedWhenClosed = NO;
        _performance.floatingPanel = YES;
        _performance.becomesKeyOnlyIfNeeded = YES;
        _performance.delegate = self;
        NSView* view = _performance.contentView;
        [view addSubview:label(QOL(@"Memory"),NSMakeRect(24,473,550,24),17)];
        _memoryStats = label(@"",NSMakeRect(24,406,562,62),14);
        [view addSubview:label(QOL(@"CPU and thermals"),NSMakeRect(24,376,550,24),17)];
        _cpuStats = label(@"",NSMakeRect(24,309,562,62),14);
        [view addSubview:label(QOL(@"Audio rendering"),NSMakeRect(24,279,550,24),17)];
        _renderStats = label(@"",NSMakeRect(24,212,562,62),14);
        [view addSubview:label(QOL(@"Output latency"),NSMakeRect(24,181,550,24),17)];
        _latencyStats = label(@"",NSMakeRect(24,132,562,44),14);
        [view addSubview:label(QOL(@"Voices and engine counters"),NSMakeRect(24,104,550,24),17)];
        _voiceStats = label(@"",NSMakeRect(24,45,562,60),14);
        for (NSTextField* stats in @[_memoryStats, _cpuStats, _renderStats, _voiceStats, _latencyStats]) {
            stats.maximumNumberOfLines = 3;
            [view addSubview:stats];
        }
        [view addSubview:button(QOL(@"Reset measurement"),NSMakeRect(24,14,174,32),self,@selector(resetPerformance:))];
        [view addSubview:label(QOL(@"Updates every second"),NSMakeRect(209,18,218,24),13)];
        [view addSubview:button(QOL(@"Focus organ"),NSMakeRect(441,14,145,32),self,@selector(front:))];
        for (NSView* item in view.subviews) [item setFrameOrigin:NSMakePoint(item.frame.origin.x,item.frame.origin.y+37)];
        _logToggle = button(_performanceLog ? QOL(@"Stop Wi-Fi logging") : QOL(@"Start Wi-Fi logging…"),NSMakeRect(24,9,174,32),self,@selector(toggleLogging:));
        [view addSubview:_logToggle];
        _logStatus = label(_performanceLog ? _performanceLog.status : QOL(@"Off"),NSMakeRect(209,12,378,24),12);
        [view addSubview:_logStatus];
        NSRect visible = (_window.screen ?: NSScreen.mainScreen).visibleFrame;
        [_performance setFrameTopLeftPoint:NSMakePoint(NSMaxX(visible) - NSWidth(_performance.frame) - 20, NSMaxY(visible) - 20)];
    }
    if (!_performanceTimer) {
        [self resetPerformance:nil];
        [self startPerformanceTimer];
    }
    [_performance makeKeyAndOrderFront:nil];
}
- (void)restoreSound:(NSDictionary*)saved {
    auto& sound = _configuration.sound;
    sound = {};
    sound.adaptiveRelease = numeric(saved[@"releases"],1) != 0;
    sound.wind = std::clamp(numeric(saved[@"wind"],.35),0.,1.);
    sound.tremDepth = std::clamp(numeric(saved[@"trem"],0),0.,1.);
    sound.tremRate = std::clamp(numeric(saved[@"rate"],5.5),2.,9.);
    sound.recordedTrem = _organ->hasRecordedTrem && numeric(saved[@"recordedTrem"],0) != 0;
    sound.swell = numeric(saved[@"swell"],0) != 0;
    NSDictionary* ranks = dictionaryValue(saved[@"ranks"]);
    [self populateVoicePicker];
    for (size_t i=0; i<_organ->stops.size(); ++i) {
        const auto& stop = _organ->stops[i];
        NSDictionary* rank = dictionaryValue(ranks[str(stop.id)]);
        sound.levelDb[i] = std::clamp(numeric(rank[@"level"],0),-12.,12.);
        sound.brightness[i] = std::clamp(numeric(rank[@"brightness"],0),-12.,12.);
    }
    [self refreshSound:nil];
}
- (void)refreshSound:(id)sender {
    (void)sender;
    if (!_organ || !_soundWindow) return;
    const auto& s = _configuration.sound;
    NSInteger i = _voicePicker.selectedTag;
    if (i < 0 || size_t(i) >= _organ->stops.size()) return;
    [_tremSource selectItemAtIndex:s.recordedTrem ? 1 : 0];
    _tremSource.enabled = _organ->hasRecordedTrem && !_loading;
    _tremSource.toolTip = _organ->hasRecordedTrem ? QOL(@"Package recordings use the original tremulant on newly played notes.") : QOL(@"This organ has no imported tremulant recordings.");
    _soundControls[2].enabled = _soundControls[3].enabled = !s.recordedTrem;
    float values[] = {float(s.adaptiveRelease),s.wind,s.tremDepth,s.tremRate,float(s.swell),s.levelDb[i],s.brightness[i]};
    for (NSUInteger k=0; k<_soundControls.count; ++k) {
        _soundControls[k].floatValue = values[k];
        NSString* value = @"";
        if (k==1 || k==2) value = [NSString stringWithFormat:@"%.0f%%",100*values[k]];
        if (k==3) value = [NSString stringWithFormat:@"%.1f Hz",values[k]];
        if (k>=5) value = [NSString stringWithFormat:@"%+.1f dB",values[k]];
        _soundValues[k].stringValue = value;
    }
}
- (void)changeTremSource:(NSPopUpButton*)sender {
    if (!_organ || !_organ->hasRecordedTrem || _loading) return;
    _pendingTremSource = @(sender.indexOfSelectedItem == 1);
    [self selectStops:_stops];
}
- (void)changeSound:(NSControl*)sender {
    if (!_organ || _loading) return;
    NSInteger i = _voicePicker.selectedTag;
    if (i < 0 || size_t(i) >= _organ->stops.size()) return;
    [self setSoundParameter:sender.tag rank:i value:sender.floatValue persist:true];
}
- (void)setSoundParameter:(NSInteger)parameter rank:(size_t)i value:(float)v persist:(bool)persist {
    if (!_organ || i >= _organ->stops.size()) return;
    auto& s = _configuration.sound;
    switch (parameter) {
        case 0: s.adaptiveRelease = v != 0; break;
        case 1: s.wind = v; break;
        case 2: s.tremDepth = v; break;
        case 3: s.tremRate = v; break;
        case 7: s.recordedTrem = v != 0; break;
        case 4: s.swell = v != 0; break;
        case 5: s.levelDb[i] = v; break;
        case 6: s.brightness[i] = v; break;
    }
    Event event; event.type = EventType::Sound; event.a = uint8_t(parameter); event.b = uint8_t(i); event.value = v;
    _engine->push(event);
    for (StopButton* tile in _stopButtons) if (size_t(tile.tag)==i) {
        tile.levelDb = s.levelDb[i]; tile.brightnessDb = s.brightness[i]; tile.needsDisplay = YES;
    }
    [self refreshSound:nil];
    if (persist) [self mixChanged];
}
- (NSDictionary*)soundSnapshot {
    const auto& s = _configuration.sound;
    NSMutableDictionary* ranks = [NSMutableDictionary dictionary];
    for (size_t j=0; j<_organ->stops.size(); ++j)
        if (s.levelDb[j] || s.brightness[j]) ranks[str(_organ->stops[j].id)] = @{@"level":@(s.levelDb[j]),@"brightness":@(s.brightness[j])};
    return @{@"releases":@(s.adaptiveRelease),@"wind":@(s.wind),@"trem":@(s.tremDepth),
        @"recordedTrem":@(s.recordedTrem),@"rate":@(s.tremRate),@"swell":@(s.swell),@"ranks":ranks};
}
- (void)showSound:(id)sender {
    (void)sender;
    if (!_organ || _loading) return;
    if (!_soundWindow) {
        _soundWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,570,432)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        _soundWindow.title = QOL(@"Quiet Organ · Organ sound"); _soundWindow.releasedWhenClosed = NO;
        NSView* view = _soundWindow.contentView;
        _soundControls = [NSMutableArray array]; _soundValues = [NSMutableArray array];
        [view addSubview:label(QOL(@"Tremulant source"),NSMakeRect(20,387,175,26),14)];
        _tremSource = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(205,384,285,32)];
        [_tremSource addItemsWithTitles:@[QOL(@"Quiet Organ model"),QOL(@"Package recordings")]];
        _tremSource.accessibilityLabel = QOL(@"Tremulant source");
        _tremSource.target = self; _tremSource.action = @selector(changeTremSource:); [view addSubview:_tremSource];
        NSArray* names = @[QOL(@"Note-length-aware releases"),QOL(@"Wind response"),QOL(@"Upper tremulant depth"),QOL(@"Tremulant rate"),
                           QOL(@"Use expression pedal for upper swell shutters"),QOL(@"Stop level"),QOL(@"Stop brightness")];
        for (NSInteger i=0; i<7; ++i) {
            CGFloat y = 342 - i*42 - (i>=5 ? 46 : 0);
            NSControl* control;
            if (i==0 || i==4) {
                control = [NSButton checkboxWithTitle:names[i] target:self action:@selector(changeSound:)];
                control.frame = NSMakeRect(20,y,505,28);
            } else {
                [view addSubview:label(names[i],NSMakeRect(20,y,180,26),14)];
                NSSlider* slider = [NSSlider sliderWithValue:0 minValue:i>=5?-12:i==3?2:0 maxValue:i>=5?12:i==3?9:1 target:self action:@selector(changeSound:)];
                slider.accessibilityLabel = names[i]; slider.continuous = NO;
                slider.frame = NSMakeRect(210,y,245,26); control = slider;
            }
            control.tag = i; [_soundControls addObject:control]; [view addSubview:control];
            NSTextField* value = label(@"",NSMakeRect(465,y,86,26),13);
            [_soundValues addObject:value]; [view addSubview:value];
        }
        _voicePicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(20,130,390,30)];
        _voicePicker.target = self; _voicePicker.action = @selector(refreshSound:);
        [self populateVoicePicker];
        [view addSubview:_voicePicker]; [_soundWindow center];
    }
    [self refreshSound:nil]; [_soundWindow makeKeyAndOrderFront:nil];
}
- (void)changeLanguage:(NSPopUpButton*)sender {
    NSString* chosen = sender.indexOfSelectedItem == 1 ? @"pl" : @"en";
    if ([chosen isEqual:QOPolish() ? @"pl" : @"en"]) return;
    [sender selectItemAtIndex:QOPolish() ? 1 : 0];
    NSAlert* confirm = [NSAlert new];
    confirm.messageText = QOL(@"Reopen Quiet Organ to change the language?");
    confirm.informativeText = QOL(@"Playback will pause briefly.");
    [confirm addButtonWithTitle:QOL(@"Reopen")]; [confirm addButtonWithTitle:QOL(@"Cancel")];
    [confirm beginSheetModalForWindow:_advanced completionHandler:^(NSModalResponse answer) {
        if (answer != NSAlertFirstButtonReturn) return;
        // Wait for normal shutdown to finish saving registration and releasing audio devices.
        NSTask* reopen = [NSTask new]; reopen.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        reopen.arguments = @[@"-c", @"while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open -a \"$2\" --args --settings",
                             @"quiet-organ-reopen", @(NSProcessInfo.processInfo.processIdentifier).stringValue, NSBundle.mainBundle.bundlePath];
        NSError* error = nil;
        if (![reopen launchAndReturnError:&error]) { [self alert:error.localizedDescription]; return; }
        NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
        [defaults setObject:chosen forKey:@"QuietOrganLanguage"];
        [defaults setObject:@[chosen] forKey:@"AppleLanguages"]; // AppKit sheets and Sparkle
        [defaults synchronize];
        [NSApp terminate:nil];
    }];
}
- (NSString*)installedOrganDirectory {
    if(testStateDirectory)return [testStateDirectory stringByAppendingPathComponent:@"Organs"];
    NSURL* music=[NSFileManager.defaultManager URLsForDirectory:NSMusicDirectory inDomains:NSUserDomainMask].firstObject;
    return [music.path stringByAppendingPathComponent:@"Quiet Organ/Organs"];
}
- (NSArray<NSString*>*)manifestsUnder:(NSString*)root {
    NSFileManager* fm=NSFileManager.defaultManager; NSMutableArray* result=[NSMutableArray array];
    for(NSString* name in [fm contentsOfDirectoryAtPath:root error:nil]){
        if([name hasPrefix:@"."])continue;
        NSString* p=[[root stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"organ.json"];
        if([fm fileExistsAtPath:p])[result addObject:p];
    } return result;
}
- (NSArray<NSString*>*)shareableOrganPaths {
    NSMutableOrderedSet* paths=[NSMutableOrderedSet orderedSetWithArray:[_library valueForKey:@"path"]];
    NSString* beside=[NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Organs"];
    [paths addObjectsFromArray:[self manifestsUnder:beside]];
    [paths addObjectsFromArray:[self manifestsUnder:[self installedOrganDirectory]]];
    return paths.array;
}
- (void)registerLibraryPath:(NSString*)path name:(NSString*)name {
    for(NSDictionary* entry in _library)if([entry[@"path"] isEqual:path])return;
    [_library addObject:@{@"path":path,@"name":name}];
}
- (void)recoverInstalledOrgans {
    for(NSString* path in [self manifestsUnder:[self installedOrganDirectory]]){
        NSString* marker=[path.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".quiet-organ-transfer"];
        if(![NSFileManager.defaultManager fileExistsAtPath:marker] || [[_library valueForKey:@"path"] containsObject:path])continue;
        NSData* data=[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        id m=data && data.length<=64*1024*1024?[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]:nil;
        if([m isKindOfClass:NSDictionary.class] && stringValue(m[@"name"]).length)[self registerLibraryPath:path name:m[@"name"]];
    }
}
- (void)showLibraryTransfer:(id)sender {(void)sender;[_libraryTransfer show];}
- (void)checkForUpdates:(NSButton*)sender {
    if (!_updater) _updater = [OrganUpdater new];
    [_updater checkFromButton:sender];
}
- (void)showAdvanced:(id)sender {
    (void)sender;
    if (!_advanced) {
        _advanced = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,720,618) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        _advanced.title = QOL(@"Quiet Organ · Settings"); _advanced.releasedWhenClosed = NO; _advanced.delegate = self; NSTabView* tabs = [[NSTabView alloc] initWithFrame:_advanced.contentView.bounds];
        tabs.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [_advanced.contentView addSubview:tabs];
        NSTabViewItem* console = [[NSTabViewItem alloc] initWithIdentifier:@"console"];
        console.label = QOL(@"Console"); console.view = _consoleSettings; [tabs addTabViewItem:console];
        NSTabViewItem* hardware = [[NSTabViewItem alloc] initWithIdentifier:@"organ"];
        hardware.label = QOL(@"Organ & MIDI");
        NSScrollView* hardwareScroll = [[NSScrollView alloc] initWithFrame:tabs.contentRect];
        hardwareScroll.hasVerticalScroller = YES;
        NSView* v = [[NSView alloc] initWithFrame:NSMakeRect(0,0,680,698)];
        hardwareScroll.documentView = v; hardware.view = hardwareScroll; [tabs addTabViewItem:hardware];
        [v scrollPoint:NSMakePoint(0,NSHeight(v.bounds))];
        _onDemandCheckbox = [NSButton checkboxWithTitle:QOL(@"Load stop samples on demand") target:self action:@selector(toggleOnDemand:)];
        [v addSubview:button(QOL(@"Organ sound…"),NSMakeRect(492,644,178,30),self,@selector(showSound:))];
        _onDemandCheckbox.frame = NSMakeRect(24,644,445,30); [v addSubview:_onDemandCheckbox];
        [v addSubview:label(QOL(@"The first activation loads the stop. Loaded samples stay in memory until you reload or switch organs."),NSMakeRect(24,612,652,28),13)];
        [v addSubview:label(QOL(@"Preferred sound output"),NSMakeRect(24,568,280,26),18)];
        _audioPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(24,526,355,32)]; _audioPicker.target = self; _audioPicker.action = @selector(selectOutput:); [v addSubview:_audioPicker];
        _bufferPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(388,526,288,32)];
        [_bufferPicker addItemsWithTitles:@[QOL(@"Buffer · Device default"),QOL(@"Buffer · 256 frames"),QOL(@"Buffer · 512 frames")]];
        [_bufferPicker selectItemAtIndex:_requestedFrames==256 ? 1 : _requestedFrames==512 ? 2 : 0];
        _bufferPicker.target=self; _bufferPicker.action=@selector(changeBuffer:); [v addSubview:_bufferPicker];
        [v addSubview:label(QOL(@"If unavailable, use built-in audio; reconnect automatically when it returns."),NSMakeRect(24,490,650,26),13)];
        [_consoleSettings addSubview:[self setupMidiButton:NSMakeRect(24,66,642,60)]];
        [v addSubview:[self setupMidiButton:NSMakeRect(24,412,642,60)]];
        [v addSubview:label(QOL(@"Lowest organ MIDI note"),NSMakeRect(24,362,500,26),16)];
        NSMutableArray* targets = [NSMutableArray array];
        for (NSString* division in @[QOL(@"Great"), QOL(@"Swell"), QOL(@"Pedals")]) {
            NSUInteger i = targets.count;
            CGFloat x = 24 + 214*i;
            [v addSubview:label(division,NSMakeRect(x,318,108,25),14)];
            NSTextField* input = [[NSTextField alloc] initWithFrame:NSMakeRect(x+110,318,70,26)];
            NSNumberFormatter* format = [NSNumberFormatter new];
            format.allowsFloats = NO; format.minimum = @0; format.maximum = @127;
            input.formatter = format;
            input.integerValue = _configuration.routes[i].targetLow;
            input.accessibilityLabel = [NSString stringWithFormat:@"%@ · %@", division, QOL(@"Lowest organ MIDI note")];
            [v addSubview:input]; [targets addObject:input];
        }
        _targetNotes = targets;
        _login = [NSButton checkboxWithTitle:QOL(@"Open automatically after login") target:self action:@selector(toggleLogin:)]; _login.frame = NSMakeRect(24,158,400,30); [v addSubview:_login];
        [v addSubview:label(QOL(@"Stop artwork"),NSMakeRect(24,125,130,25),14)];
        _artworkPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(155,122,275,30)];
        [_artworkPicker addItemsWithTitles:@[QOL(@"Plain stops"),QOL(@"Supplied artwork"),QOL(@"Glass Stops")]];
        _artworkPicker.accessibilityLabel = QOL(@"Stop artwork"); [_artworkPicker selectItemAtIndex:int(_artwork)];
        _artworkPicker.target = self; _artworkPicker.action = @selector(changeStopArtwork:); [v addSubview:_artworkPicker];
        [_consoleSettings addSubview:button(QOL(@"Check for Updates…"),NSMakeRect(486,320,180,32),self,@selector(checkForUpdates:))];
        [v addSubview:button(QOL(@"Reset MIDI mappings"),NSMakeRect(450,122,210,30),self,@selector(resetMappings:))];
        _diagnostics = label(@"",NSMakeRect(24,26,650,78),13); _diagnostics.maximumNumberOfLines = 3; [v addSubview:_diagnostics];
    }
    [self refreshAdvancedControls];
    [self syncStopControls];
    [_advanced center]; [_advanced makeKeyAndOrderFront:nil];
}
- (void)refreshAdvancedControls {
    [_audioPicker removeAllItems]; [_audioPicker addItemWithTitle:QOL(@"Built-in audio / headphones")]; _audioPicker.lastItem.representedObject = @"";
    BOOL found = !_preferredUID.length;
    for (const auto& d : outputDevices()) {
        [_audioPicker addItemWithTitle:deviceString(d.handle,kAudioObjectPropertyName)]; _audioPicker.lastItem.representedObject = str(d.uid);
        if ([str(d.uid) isEqual:_preferredUID]) { [_audioPicker selectItem:_audioPicker.lastItem]; found = YES; }
    }
    if (!found) { [_audioPicker addItemWithTitle:[QOL(@"Unavailable: ") stringByAppendingString:_preferredUID]]; _audioPicker.lastItem.representedObject = _preferredUID; [_audioPicker selectItem:_audioPicker.lastItem]; }
    _login.state = [[NSFileManager defaultManager] fileExistsAtPath:[self loginPath]] ? NSControlStateValueOn : NSControlStateValueOff;
    _onDemandCheckbox.state = _loadOnDemand ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)toggleOnDemand:(NSButton*)sender {
    if (_loading) return;
    _loadOnDemand = sender.state == NSControlStateValueOn;
    if (_organPath.length) [self loadOrgan:_organPath];
    else [self save];
}
- (void)changeBuffer:(NSPopUpButton*)sender {
    _requestedFrames = sender.indexOfSelectedItem==1 ? 256 : sender.indexOfSelectedItem==2 ? 512 : 0;
    _lastError=nil; [self stopAudio]; [self save]; [self tick:nil];
}
- (void)selectOutput:(id)sender { (void)sender; _preferredUID = _audioPicker.selectedItem.representedObject; _preferredRetryAfter = 0; [self save]; [self tick:nil]; }
- (NSButton*)setupMidiButton:(NSRect)frame {
    NSButton* setup = button(QOL(@"Setup MIDI"),frame,self,@selector(beginMidiSetup:));
    setup.bezelStyle = NSBezelStyleRegularSquare;
    setup.font = [NSFont boldSystemFontOfSize:22];
    return setup;
}
- (void)openMidiSetupFromConsole:(id)sender {
    [self showAdvanced:sender];
    [self beginMidiSetup:sender];
}
- (void)beginMidiSetup:(id)sender {
    if (_midiSetup || ![_advanced makeFirstResponder:nil]) return;
    _setupDivision = 0;
    _calibration = {};
    _setupPedal = {};
    for (NSUInteger i = 0; i < _setupRoutes.size(); ++i)
        _setupRoutes[i].targetLow = _targetNotes[i].integerValue;

    _midiSetup = [[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,540,228)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    _midiSetup.title = QOL(@"Setup MIDI");
    NSView* view = _midiSetup.contentView;
    _setupProgress = label(@"",NSMakeRect(28,177,484,22),14);
    _setupProgress.textColor = NSColor.secondaryLabelColor;
    [view addSubview:_setupProgress];
    _setupPrompt = label(@"",NSMakeRect(28,100,484,68),24);
    _setupPrompt.font = [NSFont boldSystemFontOfSize:24];
    _setupPrompt.lineBreakMode = NSLineBreakByWordWrapping; _setupPrompt.maximumNumberOfLines = 2;
    [view addSubview:_setupPrompt];
    _setupHint = label(@"",NSMakeRect(28,59,484,39),14);
    _setupHint.lineBreakMode = NSLineBreakByWordWrapping; _setupHint.maximumNumberOfLines = 2;
    [view addSubview:_setupHint];
    NSButton* cancel = button(QOL(@"Cancel"),NSMakeRect(22,15,110,32),self,@selector(cancelMidiSetup:));
    cancel.keyEquivalent = @"\e"; [view addSubview:cancel];
    _setupAction = button(QOL(@"Next"),NSMakeRect(408,15,110,32),self,@selector(startMidiLearning:));
    _setupAction.keyEquivalent = @"\r"; [view addSubview:_setupAction];

    _setupProgress.stringValue = QOL(@"Setup MIDI");
    _setupPrompt.stringValue = QOL(@"Plug your MIDI keyboard into your laptop.");
    _setupHint.stringValue = QOL(@"Click Next when you’re ready.");
    [_advanced beginSheet:_midiSetup completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            [self->_advanced close];
            [self front:nil];
        }
    }];
}
- (void)startMidiLearning:(id)sender {
    if (!_midiSetup || _midi.learn.load()) return;
    _setupAction.title = QOL(@"Done");
    _setupAction.action = @selector(finishMidiSetup:);
    [self showMidiPrompt];
    _midi.learn.store(true);
    _engine->push(Event{});
}
- (void)showMidiPrompt {
    NSArray* prompts = @[QOL(@"Hit the lowest key on the Great."), QOL(@"Hit the highest key on the Great."),
        QOL(@"Hit the lowest key on the Swell."), QOL(@"Hit the highest key on the Swell."),
        QOL(@"Hit the lowest key on the Pedals."), QOL(@"Hit the highest key on the Pedals."),
        QOL(@"Move the expression pedal."), QOL(@"MIDI setup complete.")];
    NSUInteger step = _setupDivision < 3 ? 2*_setupDivision + _calibration.haveLow
                                         : (_setupPedal.type == EventType::Midi ? 7 : 6);
    _setupProgress.stringValue = step == 7 ? QOL(@"Setup MIDI") :
        [NSString stringWithFormat:QOL(@"Step %ld of 7"), (long)step+1];
    _setupPrompt.stringValue = prompts[step];
    _setupHint.stringValue = step == 7 ? QOL(@"Click Done to save and return to the organ.") :
        (step == 6 ? QOL(@"Move only the pedal you use to control volume.") : @"");
    _setupAction.hidden = step != 7;
    _promptStarted = mach_absolute_time();
}
- (void)endMidiSetup:(NSModalResponse)result {
    _midi.learn.store(false);
    [_advanced endSheet:_midiSetup returnCode:result];
    _midiSetup = nil;
}
- (void)cancelMidiSetup:(id)sender {
    if (_midiSetup) [self endMidiSetup:NSModalResponseCancel];
}
- (void)finishMidiSetup:(id)sender {
    if (!_midiSetup || _setupPedal.type != EventType::Midi) return;
    [self learnTick:nil]; // Include the latest pedal position before returning to playback.
    [self stopAudio];
    std::copy(_setupRoutes.begin(), _setupRoutes.end(), _configuration.routes.begin());
    _configuration.expression = {_setupPedal.source, _setupPedal.status & 15, _setupPedal.a, -1};
    _savedExpression = float(_setupPedal.b) / 127.f;
    _restoreExpression = true;
    _hasCompletedMidiSetup = YES;
    _midiSetupShortcut.hidden = YES;
    [self expressionChanged]; [self save]; [self tick:nil];
    [self endMidiSetup:NSModalResponseOK];
}
- (void)windowWillClose:(NSNotification*)notification {
    if (notification.object == _advanced) [self cancelMidiSetup:nil];
    if (notification.object == _performance && !_performanceLog) {
        _audio.measure.store(false, std::memory_order_relaxed);
        [_performanceTimer invalidate];
        _performanceTimer = nil;
    }
}
- (void)resetMappings:(id)sender {
    (void)sender; [self cancelMidiSetup:nil]; [self stopAudio];
    for (int i = 0; i < 3; ++i) {
        _configuration.routes[i] = {0,uint8_t(i),36,uint8_t(i == 2 ? 67 : 96),36,uint8_t(i),true};
        _targetNotes[i].integerValue = 36;
    }
    _configuration.expression = {}; [self save]; [self tick:nil];
}
- (void)learnTick:(id)sender {
    if (_organ && !_sleeping && !_loading && !previewMode) {
        float previous = _savedExpression;
        [self captureExpression];
        if (previous != _savedExpression) [self expressionChanged];
    }
    if (!_midi.learn.load()) return;
    Event e;
    for (int i = 0; i < 512 && _midi.learning.pop(e); ++i) {
        if (_setupPedal.type == EventType::Midi) {
            if (e.source == _setupPedal.source && e.status == _setupPedal.status && e.a == _setupPedal.a)
                _setupPedal.b = e.b;
            continue;
        }
        if (e.inputHostTime < _promptStarted) continue;
        if (_setupDivision == _setupRoutes.size()) {
            if ((e.status & 0xf0) != 0xb0 || e.a >= 120) continue;
            _setupPedal = e;
        } else {
            if ((e.status & 0xf0) != 0x90 || !e.b) continue;
            Route& route = _setupRoutes[_setupDivision];
            bool waitingForHigh = _calibration.haveLow;
            if (_calibration.capture(e.source, e.status & 15, e.a, _setupDivision, route.targetLow, route)) {
                ++_setupDivision;
            } else if (waitingForHigh) {
                _setupHint.stringValue = e.source != _calibration.source || (e.status & 15) != _calibration.channel
                    ? QOL(@"Use the same keyboard and MIDI channel as the lowest key.")
                    : (e.a <= _calibration.low ? QOL(@"Choose a key above the lowest key.")
                       : QOL(@"This range exceeds MIDI note 127. Cancel and lower the target note in Organ & MIDI."));
                continue;
            }
        }
        [self showMidiPrompt];
    }
}
- (void)changeStopArtwork:(NSPopUpButton*)sender {
    _artwork = StopArtwork(sender.indexOfSelectedItem);
    [self rebuildStops]; [self save];
}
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
