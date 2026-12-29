/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#pragma once
#import "LPForwardDecls.h"

@interface LPAppSource : NSObject
{
@public
    __weak LPAppManager * _owningManager; // +0x8 (@"LPAppManager")
    __weak LPStorage * _storage; // +0x10 (@"LPStorage")
    NSString * _path; // +0x18 (@"NSString")
    NSString * _devicePath; // +0x20 (@"NSString")
    char * _rawDevicePath; // +0x28 (*)
    size_t _rawDevicePathLen; // UTF-8 byte length of _rawDevicePath
    FSEventStreamRef _fsStream; // +0x38 (^{__FSEventStream=})
    FSEventStreamRef _fsStreamOffline; // +0x40 (^{__FSEventStream=})
    unsigned long long _fsEventLastID; // +0x48 (Q)
    long long _fsEventPendingCount; // +0x50 (q)
    unsigned long long _fsEventMaxPendingID; // +0x58 (Q)
    dispatch_source_t _fsEventPendingID_timer; // +0x60 (@"NSObject<OS_dispatch_source>")
    NSString * _fsEventUUID; // +0x68 (@"NSString")
    dispatch_source_t _online_delay_timer; // +0x70 (@"NSObject<OS_dispatch_source>")
    unsigned long long _shallowPathDepth; // +0x78 (Q)
    NSOperationQueue * _processQueue; // +0x80 (@"NSOperationQueue")
    void * _fsEventAppMap; // +0x88 (^v)
    void * _fsEventMovedPathSet; // +0x90 (^v)
    unsigned long long _lastMovedID; // +0x98 (Q)
    unsigned long long _lastAliasSearchID; // +0xa0 (Q)
    dispatch_source_t _moved_folder_timer; // +0xa8 (@"NSObject<OS_dispatch_source>")
    dispatch_source_t _moved_file_timer; // +0xb0 (@"NSObject<OS_dispatch_source>")
    void * _localVolumeUUID; // +0xb8 (^{__CFUUID=})
    int _sourceFD; // +0xc0 (i)
    unsigned long long _flags; // +0xc8 (Q)
    unsigned int _setup:1; // +0xd0
    unsigned int _online:1; // +0xd0
    unsigned int _initialBringupComplete:1; // +0xd0
    long long _location; // +0xd8 (q)
}
+ (void *)diskarbitration_session;
+ (void)initialize;
+ (void)updateLatestEventIDs:(unsigned long long)eventID;
- (id)initWithSQLStatement:(sqlite3_stmt *)stmt;
- (id)storageCreationDictionary;
- (id)sourceTableName;
- (void)updateFSEventSourceStorage;
- (void)updateFSEventIDStorage;
- (void)updateFlagsStorage;
- (id)initForLocation:(long long)location;
- (void)commonInit;
- (void)dealloc;
- (id)description;
- (id)uuid;
- (void)setOwningManager:(id)manager;
- (BOOL)isShallow;
- (BOOL)isNetworkSource;
- (void)rescan;
- (void)_bringOnlineIfPossibleDelayed;
- (void)_bringOnlineIfPossible;
- (void)_bringOffline;
- (void)_startWatchingOfflineFolder:(id)path;
- (void)_stopWatchingOfflineFolder;
- (BOOL)_startWatchingForChanges:(BOOL *)needsFullScanOut;
- (void)_stopWatchingForChanges;
- (void)_fsEventPendingEvent:(unsigned long long)eventID;
- (void)_fsEventFinishedEvent:(unsigned long long)eventID;
- (void)_fsEventRootRenamedWithEventID:(unsigned long long)eventID;
- (void)_fsEventRescanAtPath:(char *)relPath eventID:(unsigned long long)eventID;
- (void)_markAppChangedC:(char *)fullPath event:(unsigned long long)eventID;
- (void)_markPathRenamedC:(char *)fullPath event:(unsigned long long)eventID;
- (void)_fileNotFoundMayBeAlias:(unsigned long long)eventID;
- (void)_fsEventFileModified:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID;
- (void)_fsEventFileDeleted:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID;
- (void)_fsEventFolderRenamed:(char *)relPath flags:(unsigned int)flags eventID:(unsigned long long)eventID;
- (void)_fsEventHistoryDone;
- (id)owningManager;
- (id)path;
- (BOOL)online;
- (void)setOnline:(BOOL)online;
- (BOOL)initialBringupComplete;
- (void)setInitialBringupComplete:(BOOL)complete;
- (void *)localVolumeUUID;
- (id)storage;
- (void)setStorage:(id)storage;
- (long long)location;
- (void)setLocation:(long long)location;
@end
