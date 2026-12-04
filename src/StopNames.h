#import <Foundation/Foundation.h>

NSDictionary<NSString*, NSString*>* loadStopNames(NSURL* catalogURL, BOOL polish = NO);
NSString* englishStopName(NSString* original, NSDictionary<NSString*, NSString*>* catalog);
NSString* localizedStopName(NSString* original, NSDictionary<NSString*, NSString*>* catalog, BOOL polish);
NSDictionary<NSString*, NSString*>* loadStopArtwork(NSURL* catalogURL);
NSString* glassArtworkName(NSString* original, NSDictionary<NSString*, NSString*>* catalog);
