/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#import "LaunchpadMaster.h"
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/mount.h>
#import <errno.h>

static dispatch_queue_t sSourceEventQueue = nil;
static dispatch_queue_t sSourceFSEventQueue = nil;
static NSHashTable *sActiveSources = nil;
static dispatch_source_t sHourlyEventIDTimer = nil;
static NSMutableSet *sTrackedSources = nil;

// Debounced app change map (replaces C++ _fsEventAppMap)
@interface _LPDebouncedAppEntry : NSObject
@property (nonatomic, assign) CFAbsoluteTime fireTime;
@property (nonatomic, assign) FSEventStreamEventId eventID;
@end

@implementation _LPDebouncedAppEntry
@end

@interface _LPFSEventAppMap : NSObject {
    NSMutableDictionary<NSString *, _LPDebouncedAppEntry *> *_entries;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    double _interval;
    __weak LPAppSource *_source;
}
- (instancetype)initWithInterval:(double)interval queue:(dispatch_queue_t)queue source:(LPAppSource *)source;
- (void)addPath:(const char *)path eventID:(FSEventStreamEventId)eventID delay:(double)delay;
- (void)invalidate;
@end

@implementation _LPFSEventAppMap

- (instancetype)initWithInterval:(double)interval queue:(dispatch_queue_t)queue source:(LPAppSource *)source {
    self = [super init];
    if (self) {
        _entries = [NSMutableDictionary dictionary];
        _queue = queue;
        _interval = interval;
        _source = source;
    }
    return self;
}

- (void)addPath:(const char *)path eventID:(FSEventStreamEventId)eventID delay:(double)delay {
    if (!path) return;
    NSString *pathStr = [NSString stringWithUTF8String:path];
    if (!pathStr) return;
    _LPDebouncedAppEntry *entry = _entries[pathStr];
    if (!entry) {
        entry = [[_LPDebouncedAppEntry alloc] init];
        _entries[pathStr] = entry;
    }
    entry.fireTime = CFAbsoluteTimeGetCurrent() + delay;
    if (eventID > entry.eventID) {
        entry.eventID = eventID;
    }
    if (!_timer) {
        __weak _LPFSEventAppMap *weakSelf = self;
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_event_handler(_timer, ^{
            [weakSelf _tick];
        });
        uint64_t intervalNs = (uint64_t)(_interval * (double)NSEC_PER_SEC);
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs), intervalNs, 0);
        dispatch_resume(_timer);
    }
}

- (void)_tick {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSMutableArray<NSString *> *readyKeys = nil;
    for (NSString *key in _entries) {
        _LPDebouncedAppEntry *entry = _entries[key];
        if (entry.fireTime <= now) {
            if (!readyKeys) readyKeys = [NSMutableArray array];
            [readyKeys addObject:key];
        }
    }
    LPAppSource *strongSource = _source;
    for (NSString *key in readyKeys) {
        _LPDebouncedAppEntry *entry = _entries[key];
        FSEventStreamEventId evID = entry.eventID;
        [_entries removeObjectForKey:key];
        if (strongSource) {
            [strongSource _markAppChangedC:(char *)[key UTF8String] event:evID];
        }
    }
    if (_entries.count == 0 && _timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
}

- (void)invalidate {
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    [_entries removeAllObjects];
}

@end

static id LPAppSourceNilToNull(id obj) {
    return obj ? obj : [NSNull null];
}

static BOOL LPAppSourceFindAppRange(const char *path, size_t *outLoc, size_t *outLen) {
    if (!path) {
        if (outLoc) *outLoc = NSNotFound;
        if (outLen) *outLen = 0;
        return NO;
    }
    const char *match = strcasestr(path, ".app");
    if (!match) {
        if (outLoc) *outLoc = NSNotFound;
        if (outLen) *outLen = 0;
        return NO;
    }
    if (outLoc) *outLoc = (size_t)(match - path);
    if (outLen) *outLen = 4;
    return (match[4] == '/' || match[4] == '\0');
}

static void LPAppSourceOfflineFSEventCallback(ConstFSEventStreamRef streamRef,
                                              void *clientCallBackInfo,
                                              size_t numEvents,
                                              void *eventPaths,
                                              const FSEventStreamEventFlags eventFlags[],
                                              const FSEventStreamEventId eventIds[]) {
    (void)streamRef;
    (void)eventPaths;
    (void)eventIds;
    LPAppSource *source = (__bridge LPAppSource *)clientCallBackInfo;
    for (size_t i = 0; i < numEvents; i++) {
        if ((eventFlags[i] & 0x10020U) == 0x20U) {
            [source _bringOnlineIfPossibleDelayed];
            break;
        }
    }
}

static void LPAppSourceFSEventCallback(ConstFSEventStreamRef streamRef,
                                       void *clientCallBackInfo,
                                       size_t numEvents,
                                       void *eventPaths,
                                       const FSEventStreamEventFlags eventFlags[],
                                       const FSEventStreamEventId eventIds[]) {
    (void)streamRef;
    LPAppSource *source = (__bridge LPAppSource *)clientCallBackInfo;
    @autoreleasepool {
        char **paths = (char **)eventPaths;
        for (size_t i = 0; i < numEvents; i++) {
            FSEventStreamEventFlags flags = eventFlags[i];
            FSEventStreamEventId evID = eventIds[i];
            char *path = paths[i];

            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_DEBUG)) {
                NSMutableString *desc = [NSMutableString string];
                [desc appendFormat:@"%llu 0x%x %s (", evID, flags, path ? path : ""];
                if (flags & kFSEventStreamEventFlagRootChanged) [desc appendString:@"kFSEventStreamEventFlagRootChanged "];
                if (flags & kFSEventStreamEventFlagHistoryDone) [desc appendString:@"kFSEventStreamEventFlagHistoryDone "];
                if (flags & kFSEventStreamEventFlagUnmount) [desc appendString:@"kFSEventStreamEventFlagUnmount "];
                if (flags & kFSEventStreamEventFlagItemRemoved) [desc appendString:@"kFSEventStreamEventFlagItemRemoved "];
                if (flags & kFSEventStreamEventFlagItemRenamed) [desc appendString:@"kFSEventStreamEventFlagItemRenamed "];
                if (flags & kFSEventStreamEventFlagItemCreated) [desc appendString:@"kFSEventStreamEventFlagItemCreated "];
                if (flags & kFSEventStreamEventFlagItemInodeMetaMod) [desc appendString:@"kFSEventStreamEventFlagItemInodeMetaMod "];
                if (flags & kFSEventStreamEventFlagItemModified) [desc appendString:@"kFSEventStreamEventFlagItemModified "];
                if (flags & kFSEventStreamEventFlagItemFinderInfoMod) [desc appendString:@"kFSEventStreamEventFlagItemFinderInfoMod "];
                if (flags & kFSEventStreamEventFlagItemChangeOwner) [desc appendString:@"kFSEventStreamEventFlagItemChangeOwner "];
                if (flags & kFSEventStreamEventFlagItemXattrMod) [desc appendString:@"kFSEventStreamEventFlagItemXattrMod "];
                if (flags & kFSEventStreamEventFlagMustScanSubDirs) [desc appendString:@"kFSEventStreamEventFlagMustScanSubDirs "];
                [desc appendString:@")"];
                os_log_debug(log, "FSEvent: %@", desc);
            }

            if (flags & kFSEventStreamEventFlagRootChanged) {
                [source _fsEventRootRenamedWithEventID:evID];
            } else {
                if (path) {
                    if (flags & kFSEventStreamEventFlagMustScanSubDirs) {
                        [source _fsEventRescanAtPath:path eventID:evID];
                    } else if (flags & kFSEventStreamEventFlagItemRemoved) {
                        [source _fsEventFileDeleted:path flags:flags eventID:evID];
                    } else if (flags & kFSEventStreamEventFlagItemRenamed) {
                        [source _fsEventFolderRenamed:path flags:flags eventID:evID];
                    } else if (flags & 0x9500U) {
                        [source _fsEventFileModified:path flags:flags eventID:evID];
                    }
                }
                if (flags & kFSEventStreamEventFlagHistoryDone) {
                    [source _fsEventHistoryDone];
                }
            }
        }
    }
}

// Dynamic DiskArbitration bindings to avoid hard-link dependency
typedef void *(*DASessionCreateFn)(CFAllocatorRef);
typedef void *(*DADiskCreateFromVolumePathFn)(CFAllocatorRef, void *, CFURLRef);
typedef CFDictionaryRef (*DADiskCopyDescriptionFn)(void *);

static void *LPAppSourceDiskArbitrationHandle(void) {
    static void *sHandle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sHandle = dlopen("/System/Library/Frameworks/DiskArbitration.framework/DiskArbitration", RTLD_LAZY);
    });
    return sHandle;
}

@implementation LPAppSource

+ (void *)diskarbitration_session {
    static void *sSession = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = LPAppSourceDiskArbitrationHandle();
        if (h) {
            DASessionCreateFn createFn = (DASessionCreateFn)dlsym(h, "DASessionCreate");
            if (createFn) {
                sSession = createFn(kCFAllocatorDefault);
            }
        }
    });
    return sSession;
}

+ (void)initialize {
    if (self == [LPAppSource class]) {
        sSourceEventQueue = dispatch_queue_create("Launch Pad Source Event", DISPATCH_QUEUE_SERIAL);
        sSourceFSEventQueue = dispatch_queue_create("Launch Pad Source FSEvent", DISPATCH_QUEUE_SERIAL);
        sActiveSources = [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory capacity:0];

        sHourlyEventIDTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sSourceFSEventQueue);
        dispatch_source_set_event_handler(sHourlyEventIDTimer, ^{
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                os_log(log, "Timer fired to update FSEventIDs for all sources");
            }
            [self updateLatestEventIDs:FSEventsGetCurrentEventId()];
        });
        uint64_t oneHourNs = 3600000000000ULL;
        dispatch_source_set_timer(sHourlyEventIDTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)oneHourNs), oneHourNs, 0);
        dispatch_resume(sHourlyEventIDTimer);
    }
}

+ (void)updateLatestEventIDs:(unsigned long long)eventID {
    dispatch_async(sSourceFSEventQueue, ^{
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
            os_log(log, "Updating all sources to eventID %lld", (long long)eventID);
        }
        for (LPAppSource *source in sActiveSources) {
            [source _fsEventPendingEvent:eventID];
            [source _fsEventFinishedEvent:eventID];
        }
    });
}

- (id)initWithSQLStatement:(sqlite3_stmt *)stmt {
    self = [super init];
    if (self) {
        const unsigned char *uuidText = sqlite3_column_text(stmt, 0);
        if (!uuidText) {
            NSLog(@"ERROR: %s %@ requires a uuid", "-[LPAppSource(LPStorage) initWithSQLStatement:]", [self class]);
            return nil;
        }
        NSString *uuidStr = [[NSString alloc] initWithUTF8String:(const char *)uuidText];
        long long loc = 0;
        if ([uuidStr isEqualTo:@"system"]) {
            loc = 2;
        } else if ([uuidStr isEqualTo:@"cryptexes"]) {
            loc = 6;
        } else if ([uuidStr isEqualTo:@"read only system"]) {
            loc = 1;
        } else if ([uuidStr isEqualTo:@"user"]) {
            loc = 3;
        } else if ([uuidStr isEqualTo:@"shared user"]) {
            loc = 4;
        } else if ([uuidStr isEqualTo:@"internal"]) {
            loc = 5;
        } else {
            return nil;
        }
        [self setLocation:loc];
        _flags = (unsigned long long)sqlite3_column_int(stmt, 1);
        _fsEventLastID = (unsigned long long)sqlite3_column_int64(stmt, 2);
        const unsigned char *fsUUIDText = sqlite3_column_text(stmt, 3);
        if (fsUUIDText) {
            _fsEventUUID = [[NSString alloc] initWithUTF8String:(const char *)fsUUIDText];
        }
    }
    return self;
}

- (id)storageCreationDictionary {
    return @{
        @"uuid": [self uuid] ?: @"",
        @"flags": @(_flags),
        @"fsevent_uuid": LPAppSourceNilToNull(_fsEventUUID),
        @"last_fsevent_id": @(_fsEventLastID),
    };
}

- (id)sourceTableName {
    return @"app_sources";
}

- (void)updateFSEventSourceStorage {
    __weak LPStorage *weakStorage = [self storage];
    if (weakStorage) {
        NSString *uuid = [self uuid];
        NSString *table = [self sourceTableName];
        NSDictionary *props = @{
            @"last_fsevent_id": @(_fsEventLastID),
            @"fsevent_uuid": LPAppSourceNilToNull(_fsEventUUID),
        };
        [weakStorage addBlockToDatabaseQueue:^{
            [weakStorage _updateAppSource:uuid properties:props inTable:table];
        }];
    }
}

- (void)updateFSEventIDStorage {
    __weak LPStorage *weakStorage = [self storage];
    if (weakStorage) {
        NSString *uuid = [self uuid];
        NSString *table = [self sourceTableName];
        NSDictionary *props = @{
            @"last_fsevent_id": @(_fsEventLastID),
        };
        [[self storage] addBlockToDatabaseQueue:^{
            [weakStorage _updateAppSource:uuid properties:props inTable:table];
        }];
    }
}

- (void)updateFlagsStorage {
    __weak LPStorage *weakStorage = [self storage];
    if (weakStorage) {
        NSString *uuid = [self uuid];
        NSString *table = [self sourceTableName];
        NSDictionary *props = @{
            @"flags": @(_flags),
        };
        [[self storage] addBlockToDatabaseQueue:^{
            [weakStorage _updateAppSource:uuid properties:props inTable:table];
        }];
    }
}

- (id)initForLocation:(long long)location {
    self = [super init];
    if (self) {
        _location = location;
        _fsEventLastID = kFSEventStreamEventIdSinceNow;
        _sourceFD = -1;
    }
    return self;
}

- (void)commonInit {
    switch (_location) {
        case 0:
            _path = nil;
            break;
        case 1:
            _path = @"/System/Applications";
            break;
        case 2:
            _path = @"/Applications";
            break;
        case 3:
            _path = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"];
            break;
        case 4:
            _path = @"/Users/Shared";
            break;
        case 5:
            _path = @"/AppleInternal/Applications";
            break;
        case 6:
            _path = @"/System/Volumes/Preboot/Cryptexes/App/System/Applications";
            break;
        default:
            break;
    }

    _processQueue = [[NSOperationQueue alloc] init];
    [_processQueue setMaxConcurrentOperationCount:1];

    _LPFSEventAppMap *appMap = [[_LPFSEventAppMap alloc] initWithInterval:1.0 queue:sSourceFSEventQueue source:self];
    _fsEventAppMap = (void *)CFBridgingRetain(appMap);

    NSMutableSet *movedSet = [[NSMutableSet alloc] init];
    _fsEventMovedPathSet = (void *)CFBridgingRetain(movedSet);

    _sourceFD = -1;

    [self _bringOnlineIfPossible];
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [sTrackedSources removeObject:self];
    if (sTrackedSources && [sTrackedSources count] == 0) {
        sTrackedSources = nil;
    }
    if (_online_delay_timer) {
        dispatch_source_cancel(_online_delay_timer);
        _online_delay_timer = nil;
    }
    if (_rawDevicePath) {
        free(_rawDevicePath);
        _rawDevicePath = NULL;
    }
    if (_localVolumeUUID) {
        CFRelease((CFTypeRef)_localVolumeUUID);
        _localVolumeUUID = NULL;
    }
    if (_fsEventAppMap) {
        _LPFSEventAppMap *appMap = CFBridgingRelease(_fsEventAppMap);
        [appMap invalidate];
        _fsEventAppMap = NULL;
    }
    if (_fsEventMovedPathSet) {
        CFRelease(_fsEventMovedPathSet);
        _fsEventMovedPathSet = NULL;
    }
}

- (id)description {
    return [NSString stringWithFormat:@"<%@: %p uuid=%@ path=%@>",
            NSStringFromClass([self class]), self, [self uuid], _path];
}

- (id)uuid {
    static NSString * const sUUIDs[7] = {
        @"error",
        @"read only system",
        @"system",
        @"user",
        @"shared user",
        @"internal",
        @"cryptexes",
    };
    if ((unsigned long long)_location < 7) {
        return sUUIDs[_location];
    }
    return nil;
}

- (void)setOwningManager:(id)manager {
    _owningManager = manager;
    if (!_setup && _owningManager != nil) {
        [self commonInit];
        _setup = 1;
    }
}

- (BOOL)isShallow {
    return (_flags & 1ULL) != 0;
}

- (BOOL)isNetworkSource {
    return (_flags & 2ULL) != 0;
}

- (void)rescan {
    [_processQueue addOperationWithBlock:^{
        CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();
        unsigned long long opts = [self isShallow] ? 8ULL : 9ULL;
        [[self owningManager] scanForApplicationsAtPath:[self path]
                                             fromSource:self
                                                options:opts
                                             completion:^{
            if (![self initialBringupComplete]) {
                [self setInitialBringupComplete:YES];
            }
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                os_log(log, "It took %f seconds to iterate all the applications in %@",
                       CFAbsoluteTimeGetCurrent() - startTime, [self path]);
            }
        }];
    }];
}

- (void)_bringOnlineIfPossibleDelayed {
    if (_online_delay_timer) {
        dispatch_source_cancel(_online_delay_timer);
        _online_delay_timer = nil;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(timer, ^{
        if (self->_online_delay_timer) {
            dispatch_source_cancel(self->_online_delay_timer);
            self->_online_delay_timer = nil;
        }
        [self _bringOnlineIfPossible];
    });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(timer);
    _online_delay_timer = timer;
}

- (void)_bringOnlineIfPossible {
    NSString *path = [self path];
    if ([self online]) {
        return;
    }
    if (path && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
        if ([self isShallow]) {
            _shallowPathDepth = [[[path stringByStandardizingPath] pathComponents] count];
        }
        dispatch_async(sSourceEventQueue, ^{
            BOOL needsFullScan = NO;
            [self _stopWatchingOfflineFolder];
            if ([self _startWatchingForChanges:&needsFullScan]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self setOnline:YES];
                    if (needsFullScan) {
                        [self rescan];
                    } else {
                        [self setInitialBringupComplete:YES];
                    }
                });
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                    os_log(log, "Bringing %@ online%{public}@.", path,
                           needsFullScan ? @" (new volume, requires full scan)" : @"");
                }
            } else {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "Failed to bring %@ online.", path);
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self setInitialBringupComplete:YES];
                });
            }
        });
    } else {
        [self _startWatchingOfflineFolder:path];
        [self setInitialBringupComplete:YES];
    }
}

- (void)_bringOffline {
    if ([self online]) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
            os_log(log, "Bringing %@ offline", [self path]);
        }
        [self setOnline:NO];
        [self _stopWatchingForChanges];
    }
}

- (void)_startWatchingOfflineFolder:(id)path {
    if (!path || _fsStreamOffline != NULL) {
        return;
    }
    FSEventStreamContext ctx = {0, (__bridge void *)self, NULL, NULL, NULL};
    NSArray *paths = @[path];
    _fsStreamOffline = FSEventStreamCreate(kCFAllocatorDefault,
                                           LPAppSourceOfflineFSEventCallback,
                                           &ctx,
                                           (__bridge CFArrayRef)paths,
                                           kFSEventStreamEventIdSinceNow,
                                           1.0,
                                           kFSEventStreamCreateFlagWatchRoot);
    if (!_fsStreamOffline) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Couldn't watch offline path %@", path);
        }
    } else {
        FSEventStreamSetDispatchQueue(_fsStreamOffline, sSourceFSEventQueue);
        FSEventStreamStart(_fsStreamOffline);
    }
}

- (void)_stopWatchingOfflineFolder {
    if (_fsStreamOffline != NULL) {
        FSEventStreamStop(_fsStreamOffline);
        FSEventStreamInvalidate(_fsStreamOffline);
        FSEventStreamRelease(_fsStreamOffline);
        _fsStreamOffline = NULL;
    }
}

- (BOOL)_startWatchingForChanges:(BOOL *)needsFullScanOut {
    NSString *path = [self path];
    NSString *devPathWithSlash = nil;
    NSString *relPath = nil;
    NSArray *watchPaths = nil;

    if (_fsStream != NULL) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Trying to start a new LPAppSource stream when previous one not closed.");
        }
        return YES;
    }
    if (!path) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Trying to watch for changes when we don't have a valid path.");
        }
        goto fail;
    }

    _sourceFD = open([path UTF8String], O_EVTONLY);
    if (_sourceFD == -1) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Failed to open fd for %@. %{public}s.", path, strerror(errno));
        }
        goto fail;
    }

    struct statfs st;
    if (fstatfs(_sourceFD, &st) != 0) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Failed to fsstatfs %@", path);
        }
        goto fail;
    }

    _devicePath = [[NSString alloc] initWithUTF8String:st.f_mntonname];
    if (_rawDevicePath) {
        free(_rawDevicePath);
        _rawDevicePath = NULL;
    }
    devPathWithSlash = [_devicePath hasSuffix:@"/"] ? _devicePath : [_devicePath stringByAppendingString:@"/"];
    const char *utf8DevicePath = [devPathWithSlash UTF8String];
    if (!utf8DevicePath) {
        goto fail;
    }
    _rawDevicePath = strdup(utf8DevicePath);
    if (!_rawDevicePath) {
        goto fail;
    }
    _rawDevicePathLen = strlen(_rawDevicePath);

    BOOL isDataVolume = [_devicePath hasPrefix:@"/System/Volumes/Data"];
    if (!isDataVolume && ![path hasPrefix:_devicePath]) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Device path %@ not a prefix of watch path %@", _devicePath, path);
        }
        goto fail;
    }

    if ([path isEqualToString:_devicePath]) {
        relPath = @"";
    } else if ([_devicePath isEqualToString:@"/"]) {
        relPath = [path substringFromIndex:[_devicePath length]];
    } else if (isDataVolume) {
        relPath = path;
    } else {
        relPath = [path substringFromIndex:[_devicePath length] + 1];
    }

    watchPaths = @[relPath];
    FSEventStreamEventId sinceWhen = kFSEventStreamEventIdSinceNow;
    BOOL needsFullScan = YES;
    dev_t devID = (dev_t)st.f_fsid.val[0];

    if ((st.f_flags & MNT_LOCAL) != 0) {
        CFUUIDRef devUUID = FSEventsCopyUUIDForDevice(devID);
        if (!devUUID) {
            if ((st.f_flags & 0x100000U) != 0) {
                if (needsFullScanOut) {
                    *needsFullScanOut = YES;
                }
                return YES;
            }
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "Failed to get a valid FSEventUUID for Device %d", (int)devID);
            }
            goto fail;
        }
        NSString *uuidStr = CFBridgingRelease(CFUUIDCreateString(kCFAllocatorDefault, devUUID));
        CFRelease(devUUID);

        if (!_fsEventUUID || !uuidStr || ![_fsEventUUID isEqualToString:uuidStr]) {
            _fsEventUUID = uuidStr;
            sinceWhen = kFSEventStreamEventIdSinceNow;
            needsFullScan = YES;
        } else {
            sinceWhen = _fsEventLastID;
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                os_log(log, "Source path %@  eventID %llu (current is %llu)",
                       _path, _fsEventLastID, FSEventsGetCurrentEventId());
            }
            needsFullScan = NO;
        }
    }

    FSEventStreamContext ctx = {0, (__bridge void *)self, NULL, NULL, NULL};
    _fsStream = FSEventStreamCreateRelativeToDevice(kCFAllocatorDefault,
                                                    LPAppSourceFSEventCallback,
                                                    &ctx,
                                                    devID,
                                                    (__bridge CFArrayRef)watchPaths,
                                                    sinceWhen,
                                                    0.0,
                                                    kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents);
    if (!_fsStream) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Failed to create an FSEventStream at %@ relative to %d", relPath, (int)devID);
        }
        goto fail;
    }

    FSEventStreamSetDispatchQueue(_fsStream, sSourceFSEventQueue);
    FSEventStreamStart(_fsStream);

    if (needsFullScanOut) {
        *needsFullScanOut = needsFullScan;
    }
    if (needsFullScan) {
        _fsEventLastID = FSEventsGetCurrentEventId();
        [sActiveSources addObject:self];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateFSEventSourceStorage];
        });
    }

    // Query DiskArbitration for network flag and local volume UUID
    void *daSession = [LPAppSource diskarbitration_session];
    void *daHandle = LPAppSourceDiskArbitrationHandle();
    if (daSession && daHandle) {
        DADiskCreateFromVolumePathFn createDisk = (DADiskCreateFromVolumePathFn)dlsym(daHandle, "DADiskCreateFromVolumePath");
        DADiskCopyDescriptionFn copyDesc = (DADiskCopyDescriptionFn)dlsym(daHandle, "DADiskCopyDescription");
        CFStringRef *netKeyPtr = (CFStringRef *)dlsym(daHandle, "kDADiskDescriptionVolumeNetworkKey");
        CFStringRef *uuidKeyPtr = (CFStringRef *)dlsym(daHandle, "kDADiskDescriptionVolumeUUIDKey");
        if (createDisk && copyDesc) {
            NSURL *volURL = [NSURL fileURLWithPath:_devicePath];
            void *disk = createDisk(kCFAllocatorDefault, daSession, (__bridge CFURLRef)volURL);
            if (disk) {
                CFDictionaryRef desc = copyDesc(disk);
                if (desc) {
                    CFBooleanRef isNet = (netKeyPtr && *netKeyPtr) ? (CFBooleanRef)CFDictionaryGetValue(desc, *netKeyPtr) : NULL;
                    if (isNet && CFBooleanGetValue(isNet)) {
                        _flags |= 2ULL;
                    } else {
                        _flags &= ~2ULL;
                        if (_localVolumeUUID) {
                            CFRelease((CFTypeRef)_localVolumeUUID);
                            _localVolumeUUID = NULL;
                        }
                        CFTypeRef volUUID = (uuidKeyPtr && *uuidKeyPtr) ? CFDictionaryGetValue(desc, *uuidKeyPtr) : NULL;
                        if (volUUID) {
                            _localVolumeUUID = (void *)CFRetain(volUUID);
                        }
                    }
                    CFRelease(desc);
                }
                CFRelease((CFTypeRef)disk);
            }
        }
    }
    return YES;

fail:
    if (_sourceFD != -1) {
        close(_sourceFD);
        _sourceFD = -1;
    }
    return NO;
}

- (void)_stopWatchingForChanges {
    if (_fsStream != NULL) {
        FSEventStreamStop(_fsStream);
        FSEventStreamInvalidate(_fsStream);
        FSEventStreamRelease(_fsStream);
        _fsStream = NULL;
        _devicePath = nil;
        if (_localVolumeUUID) {
            CFRelease((CFTypeRef)_localVolumeUUID);
            _localVolumeUUID = NULL;
        }
        _fsEventPendingCount = 0;
        [_processQueue cancelAllOperations];
        if (_sourceFD != -1) {
            close(_sourceFD);
            _sourceFD = -1;
        }
    }
}

- (void)_fsEventPendingEvent:(unsigned long long)eventID {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_fsEventLastID == kFSEventStreamEventIdSinceNow || self->_fsEventLastID < eventID) {
            if (self->_fsEventMaxPendingID < eventID) {
                self->_fsEventMaxPendingID = eventID;
            }
            self->_fsEventPendingCount++;
        }
    });
}

- (void)_fsEventFinishedEvent:(unsigned long long)eventID {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_fsEventLastID == kFSEventStreamEventIdSinceNow || self->_fsEventLastID < eventID) {
            self->_fsEventPendingCount--;
            if (self->_fsEventPendingCount <= 0) {
                self->_fsEventPendingCount = 0;
                self->_fsEventLastID = self->_fsEventMaxPendingID;
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                    os_log(log, "Updating lastEventID for %@ to %llu", self->_path, self->_fsEventLastID);
                }
                if (self->_fsEventPendingID_timer) {
                    dispatch_source_cancel(self->_fsEventPendingID_timer);
                    self->_fsEventPendingID_timer = nil;
                }
                dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_event_handler(timer, ^{
                    if (self->_fsEventPendingID_timer) {
                        dispatch_source_cancel(self->_fsEventPendingID_timer);
                        self->_fsEventPendingID_timer = nil;
                    }
                    os_log_t flushLog = LPLogSpringboard();
                    if (os_log_type_enabled(flushLog, OS_LOG_TYPE_DEFAULT)) {
                        os_log(flushLog, "Flushing lastEventID for %@ to disk %llu", self->_path, self->_fsEventLastID);
                    }
                    [self updateFSEventIDStorage];
                    [LPAppSource updateLatestEventIDs:eventID];
                });
                dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 3000000000LL), DISPATCH_TIME_FOREVER, 0);
                dispatch_resume(timer);
                self->_fsEventPendingID_timer = timer;
            }
        }
    });
}

- (void)_fsEventRootRenamedWithEventID:(unsigned long long)eventID {
    dispatch_async(dispatch_get_main_queue(), ^{
        char fdPath[1024];
        bzero(fdPath, sizeof(fdPath));
        NSString *origPath = [[self path] copy];
        if (self->_sourceFD != -1) {
            fcntl(self->_sourceFD, F_GETPATH, fdPath);
        }
        NSString *currentPath = [NSString stringWithUTF8String:fdPath];
        if ([[self path] isEqualToString:currentPath]) {
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "fsEventRootRenamed called, but the path didn't change");
            }
        } else {
            [self _bringOffline];
            if ([currentPath rangeOfString:@".Trash"].length == 0) {
                [self _fsEventFinishedEvent:eventID];
                [self _startWatchingOfflineFolder:origPath];
            } else {
                self->_fsEventUUID = nil;
                self->_fsEventLastID = 0;
                [self updateFSEventIDStorage];
                NSString *cleanPath = [origPath stringByReplacingOccurrencesOfString:@"/System/Volumes/Data/" withString:@"/"];
                [[self owningManager] notePathMissing:cleanPath fromSource:self completion:^{}];
                [self _startWatchingOfflineFolder:origPath];
            }
        }
    });
}

- (void)_fsEventRescanAtPath:(char *)relPath eventID:(unsigned long long)eventID {
    char fullPath[1024];
    strlcpy(fullPath, _rawDevicePath ? _rawDevicePath : "", sizeof(fullPath));
    if (relPath) {
        strlcat(fullPath, relPath, sizeof(fullPath));
    }
    [self _markPathRenamedC:fullPath event:eventID];
}

- (void)_markAppChangedC:(char *)fullPath event:(unsigned long long)eventID {
    if (!fullPath) return;
    NSString *pathStr = [NSString stringWithUTF8String:fullPath];
    NSString *cleanPath = [pathStr stringByReplacingOccurrencesOfString:@"/System/Volumes/Data/" withString:@"/"];
    [self _fsEventPendingEvent:eventID];
    dispatch_async(sSourceEventQueue, ^{
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:cleanPath];
        LPAppManager *mgr = self->_owningManager;
        if (!exists) {
            [mgr notePathMissing:cleanPath fromSource:self completion:^{
                [self _fsEventFinishedEvent:eventID];
            }];
        } else {
            [mgr scanForApplicationsAtPath:cleanPath fromSource:self options:2 completion:^{
                [self _fsEventFinishedEvent:eventID];
            }];
        }
    });
}

- (void)_markPathRenamedC:(char *)fullPath event:(unsigned long long)eventID {
    if (fullPath && _fsEventMovedPathSet) {
        NSMutableSet *movedSet = (__bridge NSMutableSet *)_fsEventMovedPathSet;
        NSString *pathStr = [NSString stringWithUTF8String:fullPath];
        if (pathStr) {
            [movedSet addObject:pathStr];
        }
    }
    _lastMovedID = eventID;
    if (_moved_folder_timer) {
        dispatch_source_set_timer(_moved_folder_timer, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL), DISPATCH_TIME_FOREVER, 0);
        return;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sSourceFSEventQueue);
    dispatch_source_set_event_handler(timer, ^{
        if (self->_moved_folder_timer) {
            dispatch_source_cancel(self->_moved_folder_timer);
            self->_moved_folder_timer = nil;
        }
        NSMutableSet *movedSet = (__bridge NSMutableSet *)self->_fsEventMovedPathSet;
        NSSet *snapshotPaths = [movedSet copy];
        [movedSet removeAllObjects];
        unsigned long long movedEventID = self->_lastMovedID;

        dispatch_async(sSourceEventQueue, ^{
            NSMutableSet *existingPaths = [NSMutableSet set];
            NSMutableSet *missingPaths = [NSMutableSet set];
            NSFileManager *fm = [NSFileManager defaultManager];
            BOOL shallow = [self isShallow];

            for (NSString *p in snapshotPaths) {
                if ([fm fileExistsAtPath:p]) {
                    [existingPaths addObject:p];
                } else {
                    [missingPaths addObject:p];
                }
            }

            NSSortDescriptor *sd = [NSSortDescriptor sortDescriptorWithKey:nil ascending:YES selector:@selector(compare:)];
            void (^pruneSubpaths)(NSMutableSet *) = ^(NSMutableSet *set) {
                NSArray *sorted = [set sortedArrayUsingDescriptors:@[sd]];
                NSString *prev = nil;
                for (NSString *cur in sorted) {
                    if (prev && [cur hasPrefix:prev]) {
                        [set removeObject:cur];
                    } else {
                        prev = cur;
                    }
                }
            };

            if ([existingPaths count] > 1) {
                pruneSubpaths(existingPaths);
            }
            if ([missingPaths count] > 1) {
                pruneSubpaths(missingPaths);
            }

            [self _fsEventPendingEvent:movedEventID];
            LPCompletionBlock *doneBlock = [[LPCompletionBlock alloc] initCompletionBlock:^{
                [self _fsEventFinishedEvent:movedEventID];
            }];

            unsigned long long scanOpts = shallow ? 0ULL : 1ULL;
            for (NSString *p in existingPaths) {
                NSString *clean = [p stringByReplacingOccurrencesOfString:@"/System/Volumes/Data/" withString:@"/"];
                [self->_owningManager scanForApplicationsAtPath:clean fromSource:self options:scanOpts completion:^{
                    (void)doneBlock;
                }];
            }
            for (NSString *p in missingPaths) {
                NSString *clean = [p stringByReplacingOccurrencesOfString:@"/System/Volumes/Data/" withString:@"/"];
                [self->_owningManager notePathMissing:clean fromSource:self completion:^{
                    (void)doneBlock;
                }];
            }
        });
    });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL), DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(timer);
    _moved_folder_timer = timer;
}

- (void)_fileNotFoundMayBeAlias:(unsigned long long)eventID {
    _lastAliasSearchID = eventID;
    if (_moved_file_timer) {
        dispatch_source_set_timer(_moved_file_timer, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL), DISPATCH_TIME_FOREVER, 0);
        return;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sSourceEventQueue);
    dispatch_source_set_event_handler(timer, ^{
        if (self->_moved_file_timer) {
            dispatch_source_cancel(self->_moved_file_timer);
            self->_moved_file_timer = nil;
        }
        unsigned long long aliasEvID = self->_lastAliasSearchID;
        [self _fsEventPendingEvent:aliasEvID];
        [self->_owningManager checkMissingAliasesFromSource:self completion:^{
            [self _fsEventFinishedEvent:aliasEvID];
        }];
        self->_lastAliasSearchID = 0;
    });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL), DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(timer);
    _moved_file_timer = timer;
}

- (void)_fsEventFileModified:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID {
    size_t loc = NSNotFound, len = 0;
    BOOL isApp = LPAppSourceFindAppRange(relPath, &loc, &len);
    BOOL isFile = ((flags >> 16) & 1) != 0;
    if (!isFile && !isApp) {
        return;
    }
    char fullPath[1024];
    strlcpy(fullPath, _rawDevicePath ? _rawDevicePath : "", sizeof(fullPath));
    if (relPath) {
        strlcat(fullPath, relPath, sizeof(fullPath));
    }
    if (isApp) {
        size_t cutIdx = (size_t)_rawDevicePathLen + loc + len;
        if (cutIdx < sizeof(fullPath)) {
            fullPath[cutIdx] = '\0';
        }
        _LPFSEventAppMap *appMap = (__bridge _LPFSEventAppMap *)_fsEventAppMap;
        [appMap addPath:fullPath eventID:eventID delay:5.0];
    } else if (LPPathIsFinderAlias(fullPath)) {
        NSString *pathStr = [[NSString alloc] initWithCString:fullPath encoding:NSUTF8StringEncoding];
        NSString *cleanPath = [pathStr stringByReplacingOccurrencesOfString:@"/System/Volumes/Data/" withString:@"/"];
        [self _fsEventPendingEvent:eventID];
        [_owningManager scanForApplicationsAtPath:cleanPath fromSource:self options:2 completion:^{
            [self _fsEventFinishedEvent:eventID];
        }];
    }
}

- (void)_fsEventFileDeleted:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID {
    size_t loc = NSNotFound, len = 0;
    BOOL isApp = LPAppSourceFindAppRange(relPath, &loc, &len);
    if (isApp) {
        char fullPath[1024];
        strlcpy(fullPath, _rawDevicePath ? _rawDevicePath : "", sizeof(fullPath));
        if (relPath) {
            strlcat(fullPath, relPath, sizeof(fullPath));
        }
        size_t cutIdx = (size_t)_rawDevicePathLen + loc + len;
        if (cutIdx < sizeof(fullPath)) {
            fullPath[cutIdx] = '\0';
        }
        _LPFSEventAppMap *appMap = (__bridge _LPFSEventAppMap *)_fsEventAppMap;
        [appMap addPath:fullPath eventID:eventID delay:5.0];
    } else if (((flags >> 16) & 1) != 0) {
        dispatch_async(sSourceEventQueue, ^{
            [self _fileNotFoundMayBeAlias:eventID];
        });
    }
}

- (void)_fsEventFolderRenamed:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID {
    size_t loc = NSNotFound, len = 0;
    BOOL isApp = LPAppSourceFindAppRange(relPath, &loc, &len);
    char fullPath[1024];
    strlcpy(fullPath, _rawDevicePath ? _rawDevicePath : "", sizeof(fullPath));
    if (relPath) {
        strlcat(fullPath, relPath, sizeof(fullPath));
    }
    if (isApp) {
        size_t cutIdx = (size_t)_rawDevicePathLen + loc + len;
        if (cutIdx < sizeof(fullPath)) {
            fullPath[cutIdx] = '\0';
        }
        _LPFSEventAppMap *appMap = (__bridge _LPFSEventAppMap *)_fsEventAppMap;
        [appMap addPath:fullPath eventID:eventID delay:5.0];
    } else if (((flags >> 16) & 1) == 0) {
        [self _markPathRenamedC:fullPath event:eventID];
    } else {
        NSString *pathStr = [[NSString alloc] initWithUTF8String:fullPath];
        dispatch_async(sSourceEventQueue, ^{
            if ([[NSFileManager defaultManager] fileExistsAtPath:pathStr]) {
                if (LPPathIsFinderAlias([pathStr UTF8String])) {
                    dispatch_async(sSourceFSEventQueue, ^{
                        _LPFSEventAppMap *appMap = (__bridge _LPFSEventAppMap *)self->_fsEventAppMap;
                        [appMap addPath:[pathStr UTF8String] eventID:eventID delay:5.0];
                    });
                }
            } else {
                [self _fileNotFoundMayBeAlias:eventID];
            }
        });
    }
}

- (void)_fsEventHistoryDone {
    FSEventStreamEventId currentID = FSEventsGetCurrentEventId();
    [sActiveSources addObject:self];
    [self _fsEventPendingEvent:currentID];
    [self _fsEventFinishedEvent:currentID];
}

- (id)owningManager {
    return _owningManager;
}

- (id)path {
    return _path;
}

- (BOOL)online {
    return _online != 0;
}

- (void)setOnline:(BOOL)online {
    _online = online ? 1 : 0;
}

- (BOOL)initialBringupComplete {
    return _initialBringupComplete != 0;
}

- (void)setInitialBringupComplete:(BOOL)complete {
    _initialBringupComplete = complete ? 1 : 0;
}

- (void *)localVolumeUUID {
    return _localVolumeUUID;
}

- (id)storage {
    return _storage;
}

- (void)setStorage:(id)storage {
    _storage = storage;
}

- (long long)location {
    return _location;
}

- (void)setLocation:(long long)location {
    _location = location;
}

@end
