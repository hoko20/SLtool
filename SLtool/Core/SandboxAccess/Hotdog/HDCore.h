//
//  HDCore.h
//  HD Files
//
//  GPL-3.0-or-later.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Main-thread edit state shared by all three editors. A successful completion
// clears dirty only when no newer revision was made after beginSave.
@interface HDEditState : NSObject
@property (nonatomic, readonly) NSUInteger revision;
@property (nonatomic, readonly, getter=isDirty) BOOL dirty;
@property (nonatomic, readonly, getter=isSaving) BOOL saving;
- (void)noteChange;
- (NSUInteger)beginSave;
- (void)finishSave:(BOOL)success revision:(NSUInteger)savedRevision;
- (void)discard;
@end

// Parses pairs of ASCII hex digits separated by whitespace. Property-list data
// may also contain angle brackets; the hex editor does not accept them.
NSData *_Nullable HDParseHex(NSString *text, BOOL allowAngleBrackets);

// Hex editor input for exactly `count` bytes (no angle brackets). Text longer
// than HDHexExactInputCharacterLimit(count) is rejected before it is scanned,
// and parsing stops at the first byte past `count`, so the result never holds
// more than `count` bytes. nil for invalid, too short or too long input.
NSUInteger HDHexExactInputCharacterLimit(NSUInteger count);
NSData *_Nullable HDParseHexExactly(NSString *text, NSUInteger count);

// Overflow-safe validation for an in-place patch range.
BOOL HDPatchRangeValid(unsigned long long offset, NSUInteger length, unsigned long long fileSize);

// Documents and Library are always represented. YES means copy from the
// backup; NO means deliberately purge the current part during restore.
NSDictionary<NSString *, NSNumber *> *HDRestorePlan(BOOL hasDocuments, BOOL hasLibrary);

NS_ASSUME_NONNULL_END
