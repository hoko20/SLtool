//
//  HDLocalization.m
//  HD Files
//

#import "HDLocalization.h"

// An immutable string that the lookup helpers recognize and pass through.
@interface HDVerbatimString : NSString
@end

@implementation HDVerbatimString {
    NSString *_text;
}

- (instancetype)initWithText:(NSString *)text
{
    if ((self = [super init])) _text = [text copy];
    return self;
}

- (NSUInteger)length { return _text.length; }
- (unichar)characterAtIndex:(NSUInteger)index { return [_text characterAtIndex:index]; }
- (void)getCharacters:(unichar *)buffer range:(NSRange)range { [_text getCharacters:buffer range:range]; }
- (id)copyWithZone:(NSZone *)__unused zone { return self; }

@end

NSString *HDVerbatim(NSString *text)
{
    if (!text || [text isKindOfClass:HDVerbatimString.class]) return text;
    return [[HDVerbatimString alloc] initWithText:text];
}

BOOL HDIsVerbatim(NSString *text)
{
    return [text isKindOfClass:HDVerbatimString.class];
}

NSString *HDLocalized(NSString *key)
{
    if (!key.length || HDIsVerbatim(key)) return key;
    return NSLocalizedString(key, nil);
}

NSString *HDLocalizedNullable(NSString *text)
{
    return text ? HDLocalized(text) : nil;
}

NSString *HDLocalizedFormat(NSString *key, ...)
{
    va_list args;
    va_start(args, key);
    NSString *format = HDLocalized(key);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return text;
}
