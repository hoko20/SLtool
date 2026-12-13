//
//  HDLaunchServices.h
//  HD Files
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Human app name for a bundle id, from LaunchServices' database (read from
// lsd's container), a built-in table of Apple services, or the parent app.
NSString *_Nullable hd_display_name(NSString *_Nullable bundleID);

// Bundle id of an app or extension data container (/private/var/mobile/
// Containers/Data/...) or an app bundle container, from the same
// LaunchServices database. For iOS 27.2, where the containers' identifier
// attribute can't be read. Nil if unknown.
NSString *_Nullable hd_bundle_id_for_container(NSString *path);

// Whether the name database is loaded; loading it (blocking, off the main
// thread) the first time can take a while, so screens show a status for it.
BOOL hd_display_names_loaded(void);
void hd_load_display_names(void);
// After a user's refresh: search for a database that wasn't found before
// right away instead of waiting a day.
void hd_display_names_reset_miss(void);
// Every app and extension data container the LaunchServices database lists,
// read from storeHint (remembered when it parses) or the remembered location.
// Never scans. Nil when there's no usable database.
NSArray<NSString *> *_Nullable hd_ls_container_paths(NSString *_Nullable storeHint);
// The .app bundle of an installed app, from the same database (for icons
// where iOS won't hand them out). Nil if unknown.
NSString *_Nullable hd_bundle_path_for_id(NSString *bundleID);
// The app bundle containers (/private/var/containers/Bundle/Application/
// <UUID>) of installed apps, from the same database; empty if unknown.
// hd_bundle_id_for_container also labels these.
NSArray<NSString *> *hd_ls_bundle_containers(void);

NS_ASSUME_NONNULL_END
