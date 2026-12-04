#import "StopNames.h"

static NSDictionary<NSString*, NSString*>* loadStopAttributes(NSURL* catalogURL, NSString* attribute) {
    if (!catalogURL) return @{};
    NSXMLDocument* xml = [[NSXMLDocument alloc] initWithContentsOfURL:catalogURL options:0 error:nil];
    NSMutableDictionary* names = [NSMutableDictionary dictionary];
    for (NSXMLElement* stop in [xml.rootElement elementsForName:@"stop"]) {
        NSString* label = [stop attributeForName:attribute].stringValue;
        if ([label hasPrefix:@"@drawable/"]) label = label.lastPathComponent;
        NSArray* aliases = [[stop attributeForName:@"aliases"].stringValue componentsSeparatedByString:@"|"];
        if (label.length) for (NSString* alias in aliases) names[alias] = label;
    }
    return [names copy];
}

NSDictionary<NSString*, NSString*>* loadStopNames(NSURL* catalogURL, BOOL polish) {
    return loadStopAttributes(catalogURL, polish ? @"pl" : @"label");
}

NSDictionary<NSString*, NSString*>* loadStopArtwork(NSURL* catalogURL) {
    return loadStopAttributes(catalogURL, @"art");
}

static NSRegularExpression* pattern(NSString* expression) {
    return [NSRegularExpression regularExpressionWithPattern:expression options:0 error:nil];
}

// Remove a pitch or rank suffix and return its numeric part.
static NSString* takeSuffix(NSString* __strong& name, NSRegularExpression* regex) {
    NSTextCheckingResult* match = [regex firstMatchInString:name options:0 range:NSMakeRange(0,name.length)];
    if (!match) return @"";
    NSString* value = [name substringWithRange:[match rangeAtIndex:1]];
    name = [name substringToIndex:match.range.location];
    return value;
}

static NSString* stopAttribute(NSString* original, NSDictionary<NSString*, NSString*>* catalog, BOOL polish, BOOL artwork) {
    static NSRegularExpression* division = pattern(@"(?i)^(?:(?:P|I{1,3})\\s+|(?:Lower|Upper|Pedal)\\s*·\\s*)");
    static NSRegularExpression* ranks = pattern(@"(?i)\\s*(\\d+)\\s*[xf]$");
    static NSRegularExpression* pitch = pattern(@"\\s*(\\d+(?:\\s+\\d+/\\d+|/\\d+)?)['′]?$");
    NSCharacterSet* whitespace = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString* name = [original stringByTrimmingCharactersInSet:whitespace];
    name = [division stringByReplacingMatchesInString:name options:0 range:NSMakeRange(0,name.length) withTemplate:@""];
    name = [name stringByReplacingOccurrencesOfString:@"\\s+" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0,name.length)];
    NSString* range = @"";
    if ([name rangeOfString:@"\\d(?:Desc|Bass)$" options:NSRegularExpressionSearch].location != NSNotFound) {
        range = [name hasSuffix:@"Desc"] ? (polish ? @" (dyszkant)" : @"Treble ") : (polish ? @" (bas)" : @"Bass ");
        name = [name substringToIndex:name.length-4];
    }
    NSString* count = takeSuffix(name,ranks);
    NSString* feet = takeSuffix(name,pitch);
    NSString* key = [[name stringByTrimmingCharactersInSet:whitespace] decomposedStringWithCanonicalMapping];
    key = [key stringByReplacingOccurrencesOfString:@"\\p{M}+" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0,key.length)];
    NSString* label = catalog[key.lowercaseString];
    if (artwork) return label;
    if (!label) return original;
    NSMutableString* result = [NSMutableString stringWithFormat:@"%@%@",polish ? label : range,polish ? range : label];
    if ([count isEqual:@"5"]) [result appendString:@" V"];
    else if ([count isEqual:@"4"]) [result appendString:@" IV"];
    else if (count.length) [result appendFormat:polish ? @" (rzędy: %@)" : @" (%@ ranks)",count];
    if (feet.length) {
        feet = [feet stringByReplacingOccurrencesOfString:@" 2/3" withString:@"⅔"];
        feet = [feet stringByReplacingOccurrencesOfString:@" 1/3" withString:@"⅓"];
        feet = [feet stringByReplacingOccurrencesOfString:@" 3/5" withString:@"⅗"];
        [result appendFormat:@" %@′",feet];
    }
    return result;
}

NSString* glassArtworkName(NSString* original, NSDictionary<NSString*, NSString*>* catalog) {
    return stopAttribute(original, catalog, NO, YES);
}

NSString* localizedStopName(NSString* original, NSDictionary<NSString*, NSString*>* catalog, BOOL polish) {
    return stopAttribute(original, catalog, polish, NO);
}

NSString* englishStopName(NSString* original, NSDictionary<NSString*, NSString*>* catalog) {
    return localizedStopName(original, catalog, NO);
}
