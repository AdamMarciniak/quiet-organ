#import "Localization.h"

BOOL QOPolish(void) {
    // Freeze the language for this run, including the sheet confirming a relaunch.
    static BOOL polish;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        polish = [[NSUserDefaults.standardUserDefaults stringForKey:@"QuietOrganLanguage"] isEqual:@"pl"];
    });
    return polish;
}

NSString* QOText(NSString* english, BOOL polish) {
    if (!polish || !english.length) return english;
    static NSBundle* translations;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL* url = [NSBundle.mainBundle URLForResource:@"pl" withExtension:@"lproj"];
        if (url) translations = [NSBundle bundleWithURL:url];
    });
    return [translations localizedStringForKey:english value:english table:nil] ?: english;
}

NSString* QOL(NSString* english) { return QOText(english, QOPolish()); }

// Diagnostic messages can contain a file path, manifest field, or operating-system error.
// Translate only the program's own message and preserve the variable detail verbatim.
NSString* QODiagnostic(NSString* message, BOOL polish) {
    if (!polish || !message.length) return message;
    NSString* translated = QOText(message, YES);
    if (![translated isEqual:message]) return translated;
    for (NSString* separator in @[@" — ", @": "]) {
        NSRange r = [message rangeOfString:separator options:NSBackwardsSearch];
        if (r.location == NSNotFound) continue;
        NSString* prefix = [message substringToIndex:r.location];
        NSString* suffix = [message substringFromIndex:NSMaxRange(r)];
        NSString* key = [prefix stringByAppendingString:separator];
        NSString* localizedPrefix = QOText(key, YES);
        if (![localizedPrefix isEqual:key]) return [localizedPrefix stringByAppendingString:suffix];
        return [NSString stringWithFormat:@"%@%@%@",QOText(prefix,YES),separator,QOText(suffix,YES)];
    }
    NSString* coreAudio = @"Core Audio error ";
    if ([message hasPrefix:coreAudio])
        return [QOText(coreAudio, YES) stringByAppendingString:[message substringFromIndex:coreAudio.length]];
    return message;
}
