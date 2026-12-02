// Optional native integration fixture. Set the app volume to zero before sending notes.
#include <CoreMIDI/CoreMIDI.h>
#include <CoreFoundation/CoreFoundation.h>
#include <iostream>
#include <sstream>
int main() {
    MIDIClientRef client = 0; MIDIEndpointRef source = 0;
    if (MIDIClientCreate(CFSTR("Quiet Organ Test"),nullptr,nullptr,&client) ||
        MIDISourceCreate(client,CFSTR("Quiet Organ Test Console"),&source)) return 1;
    SInt32 uid = 0; MIDIObjectGetIntegerProperty(source,kMIDIPropertyUniqueID,&uid);
    std::cout << "Virtual MIDI source " << uid << ". Enter decimal status note/controller value; q to quit.\n" << std::flush;
    std::string line;
    while (std::getline(std::cin,line) && line != "q") {
        int a,b,c; std::istringstream in(line);
        if (!(in >> a >> b >> c) || a < 128 || a > 239 || b < 0 || b > 127 || c < 0 || c > 127) continue;
        Byte bytes[] = {Byte(a),Byte(b),Byte(c)};
        MIDIPacketList packets{}; auto packet = MIDIPacketListInit(&packets);
        MIDIPacketListAdd(&packets,sizeof(packets),packet,0,3,bytes);
        std::cout << "MIDIReceived status: " << MIDIReceived(source,&packets) << '\n' << std::flush;
    }
    MIDIEndpointDispose(source); MIDIClientDispose(client);
}
