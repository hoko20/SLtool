//
//  HDLocalization.h
//  HD Files
//
//  Shared runtime localization helpers. English source strings are the keys;
//  the <lang>.lproj tables supply the translations and en.lproj is the
//  identity fallback.
//
//  Keys and presentation text are different things. HDLocalized and every
//  helper that takes a key (hd_alert_controller, hd_alert_action, hd_alert,
//  HDLocalizedNullable) look the text up. Text that is already localized, or
//  raw data (file, plist key, column, app names, error strings), must be
//  wrapped in HDVerbatim so it is shown exactly as it is: in Italian "Date"
//  becomes "Data", which would otherwise be translated again to "Dati".
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSString *HDLocalized(NSString *key);
NSString *_Nullable HDLocalizedNullable(NSString *_Nullable text);
NSString *HDLocalizedFormat(NSString *key, ...) NS_FORMAT_FUNCTION(1, 2);

// Marks text as final presentation text: the key-taking helpers return it
// unchanged. The mark is kept by -copy but not by derived strings
// (appending, formatting), so wrap the final string.
NSString *_Nullable HDVerbatim(NSString *_Nullable text);
BOOL HDIsVerbatim(NSString *_Nullable text);

NS_ASSUME_NONNULL_END
