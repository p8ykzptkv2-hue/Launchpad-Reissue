/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#import "LaunchpadMaster.h"
#import <ImageIO/ImageIO.h>
#import <sys/stat.h>

extern CFDictionaryRef _CFCopySystemVersionDictionary(void);
extern const CFStringRef _kCFSystemVersionBuildVersionKey;
extern const CFStringRef kCGImageSourceSkipMetadata;

static NSString * const LPAppStorageDatabaseResetdNotification = @"LPAppStorageDatabaseResetdNotification";

static NSString *LPColumnString(sqlite3_stmt *stmt, int col) {
    const unsigned char *text = sqlite3_column_text(stmt, col);
    if (text == NULL) {
        return nil;
    }
    return [NSString stringWithUTF8String:(const char *)text];
}

static void LPReportDatabaseFailureTelemetry(long long errorCode, BOOL fatal, BOOL incomplete) {
    // Original Dock sends CoreAnalytics event "com.apple.ec.Launchpad.databaseFailure"
    (void)errorCode;
    (void)fatal;
    (void)incomplete;
}

static int LPStorageTraceCallback(unsigned int traceEvent, void *ctx, void *p, void *x) {
    (void)ctx;
    if (traceEvent == SQLITE_TRACE_CLOSE) {
        NSLog(@"LPStorage Trace: Databse closed");
        return 0;
    }
    if (traceEvent == SQLITE_TRACE_STMT) {
        const char *sqlStr = (const char *)x;
        NSString *output = nil;
        if (sqlStr != NULL && sqlStr[0] == '-' && sqlStr[1] == '-') {
            output = [NSString stringWithUTF8String:sqlStr];
        } else if (p != NULL) {
            char *expanded = sqlite3_expanded_sql((sqlite3_stmt *)p);
            if (expanded != NULL) {
                output = [NSString stringWithUTF8String:expanded];
                sqlite3_free(expanded);
            }
        }
        NSLog(@"LPStorage Trace: %@", output);
        return 0;
    }
    return 0;
}

static void LPPrintSQLiteValue(sqlite3_value *val) {
    switch (sqlite3_value_type(val)) {
        case SQLITE_INTEGER:
            printf("%lld", sqlite3_value_int64(val));
            break;
        case SQLITE_FLOAT:
            printf("%f", sqlite3_value_double(val));
            break;
        case SQLITE_TEXT:
            printf("%s", (const char *)sqlite3_value_text(val));
            break;
        case SQLITE_BLOB:
            printf("BLOB");
            break;
        case SQLITE_NULL:
            printf("NULL");
            break;
        default:
            printf("UNKNOWN");
            break;
    }
}

static void LPStorageDebugSQLFunction(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    if (argc == 0) {
        sqlite3_result_error(ctx, "incorrect args", 1);
        return;
    }
    for (int i = 0; i < argc; i++) {
        LPPrintSQLiteValue(argv[i]);
    }
    putchar('\n');
}

static void LPApplyLoadedChildren(LPGroup *parent, NSArray *children) {
    if ([children count] == 0) {
        return;
    }
    if ([parent isKindOfClass:[LPRoot class]]) {
        [(LPRoot *)parent setRawChildren:children];
    } else {
        [[parent children] addObjectsFromArray:children];
    }
}

static BOOL LPValidateChildrenOfClass(LPGroup *container, Class expectedClass) {
    for (id child in [container storageChildren]) {
        if (![child isKindOfClass:expectedClass]) {
            return NO;
        }
    }
    return YES;
}

static NSData *LPPNGDataForCGImage(id imageObj) {
    if (imageObj == nil) {
        return nil;
    }
    CGImageRef image = (__bridge CGImageRef)imageObj;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    NSData *result = nil;
    if (dest != NULL) {
        CGImageDestinationAddImage(dest, image, NULL);
        if (CGImageDestinationFinalize(dest)) {
            result = data;
        }
        CFRelease(dest);
    }
    return result;
}

static id LPObjectOrNSNull(id obj) {
    return obj != nil ? obj : [NSNull null];
}

static void LPReadCachedImageFromStatement(sqlite3_stmt *stmt, int *column, void (^handler)(NSInteger size, id image)) {
    int col = *column;
    *column = col + 1;
    int size = sqlite3_column_int(stmt, col);

    const void *blob = sqlite3_column_blob(stmt, *column);
    col = *column;
    *column = col + 1;
    int numBytes = sqlite3_column_bytes(stmt, col);

    CGImageRef cgImage = NULL;
    if (blob != NULL && numBytes > 0) {
        NSData *data = [NSData dataWithBytes:blob length:(NSUInteger)numBytes];
        if (data != nil) {
            CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            if (source != NULL) {
                NSDictionary *options = @{
                    (__bridge NSString *)kCGImageSourceSkipMetadata: @YES,
                    (__bridge NSString *)kCGImageSourceShouldCache: @NO,
                };
                cgImage = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
                CFRelease(source);
            }
        }
    }

    NSInteger effectiveSize = (cgImage != NULL) ? (NSInteger)size : 0;
    id imageObj = CFBridgingRelease(cgImage);
    handler(effectiveSize, imageObj);
}

static const char * const kLPCreateDatabaseSchemaSQL =
"BEGIN EXCLUSIVE;"
"CREATE TABLE dbinfo (key VARCHAR, value VARCHAR);"
"CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);"
"CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, storeid VARCHAR,category_id INTEGER, moddate REAL, bookmark BLOB);"
"CREATE TABLE groups (item_id INTEGER PRIMARY KEY, category_id INTEGER, title VARCHAR);"
"CREATE TABLE downloading_apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, storeid VARCHAR, category_id INTEGER, install_path VARCHAR);"
"CREATE TABLE categories (rowid INTEGER PRIMARY KEY ASC, uti VARCHAR);"
"CREATE TABLE app_sources (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, bookmark BLOB, last_fsevent_id INTEGER, fsevent_uuid VARCHAR);"
"CREATE TABLE image_cache (item_id INTEGER, size_big INTEGER, size_mini INTEGER, image_data BLOB, image_data_mini BLOB);"
"CREATE TRIGGER update_items_order BEFORE UPDATE OF ordering ON items WHEN new.ordering > old.ordering AND 0 == (SELECT value FROM dbinfo WHERE key='ignore_items_update_triggers')\n"
"BEGIN\n"
"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"\tUPDATE items SET ordering = ordering - 1 WHERE parent_id = old.parent_id AND ordering BETWEEN old.ordering and new.ordering;\n"
"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
"END;\n"
"CREATE TRIGGER update_items_order_backwards BEFORE UPDATE OF ordering ON items WHEN new.ordering < old.ordering AND 0 == (SELECT value FROM dbinfo WHERE key='ignore_items_update_triggers')\n"
"BEGIN\n"
"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"\tUPDATE items SET ordering = ordering + 1 WHERE parent_id = old.parent_id AND ordering BETWEEN new.ordering and old.ordering;\n"
"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
"END;\n"
"CREATE TRIGGER update_item_parent AFTER UPDATE OF parent_id ON items WHEN 0 == (SELECT value FROM dbinfo WHERE key='ignore_items_update_triggers')\n"
"BEGIN\n"
"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"\tUPDATE items SET ordering = (SELECT ifnull(MAX(ordering),0)+1 FROM items WHERE parent_id=new.parent_id AND ROWID!=old.rowid) WHERE ROWID=old.rowid;\n"
"\tUPDATE items SET ordering = ordering - 1 WHERE parent_id = old.parent_id and ordering > old.ordering;\n"
"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
"END;"
"CREATE TRIGGER insert_item AFTER INSERT on items WHEN 0 == (SELECT value FROM dbinfo WHERE key='ignore_items_update_triggers')\n"
"BEGIN\n"
"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"\tUPDATE items SET ordering = (SELECT ifnull(MAX(ordering),0)+1 FROM items WHERE parent_id=new.parent_id) WHERE ROWID=new.rowid;\n"
"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
"END;\n"
"CREATE TRIGGER app_inserted AFTER INSERT ON items WHEN new.type = 4 OR new.type = 5\n"
"BEGIN\n"
"\tINSERT INTO image_cache VALUES (new.rowid,0,0,NULL,NULL);\n"
"END;"
"CREATE TRIGGER app_deleted AFTER DELETE ON items WHEN old.type = 4 OR old.type = 5\n"
"BEGIN\n"
"\tDELETE FROM image_cache WHERE item_id=old.rowid;\n"
"END;\n"
"CREATE TRIGGER item_deleted AFTER DELETE ON items\n"
"BEGIN\n"
"\tDELETE FROM apps WHERE rowid=old.rowid;\n"
"\tDELETE FROM groups WHERE item_id=old.rowid;\n"
"\tDELETE FROM downloading_apps WHERE item_id=old.rowid;\n"
"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"\tUPDATE items SET ordering = ordering - 1 WHERE old.parent_id = parent_id AND ordering > old.ordering;\n"
"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
"END;\n"
"CREATE INDEX items_uuid_index ON items (uuid);\n"
"CREATE INDEX items_ordering_index ON items (parent_id,ordering);\n"
"CREATE INDEX items_type ON items (type);\n"
"CREATE INDEX image_cache_index ON image_cache (item_id);\n"
"INSERT INTO dbinfo (key,value) VALUES ('ignore_items_update_triggers',0);\n"
"INSERT INTO dbinfo (key,value) VALUES ('setup_incomplete',1);\n"
"UPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
"INSERT INTO items (rowid,uuid,parent_id,type, ordering) VALUES (1, 'ROOTPAGE',0, 1, 0);\n"
"INSERT INTO groups (item_id) VALUES (1);\n"
"INSERT INTO dbinfo (key,value) VALUES ('launchpad_root',1);\n"
"INSERT INTO items (rowid,uuid,parent_id,type, ordering) VALUES (2, 'HOLDINGPAGE',1, 3, 0);\n"
"INSERT INTO groups (item_id) VALUES (2);\n"
"INSERT INTO items (rowid,uuid,parent_id,type, ordering) VALUES (4, 'HOLDINGPAGE_DB',3, 3, 0);\n"
"INSERT INTO groups (item_id) VALUES (4);\n"
"INSERT INTO items (rowid,uuid,parent_id,type, ordering) VALUES (5, 'ROOTPAGE_VERS',0, 1, 0);\n"
"INSERT INTO groups (item_id) VALUES (5);\n"
"INSERT INTO dbinfo (key,value) VALUES ('launchpad_version_root',5);\n"
"INSERT INTO items (rowid,uuid,parent_id,type, ordering) VALUES (6, 'HOLDINGPAGE_VERS',5, 3, 0);\n"
"INSERT INTO groups (item_id) VALUES (6);\n"
"UPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n";

@implementation LPStorage

+ (id)currentLocalization {
    static NSString *sLocalization = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLocalization = [[NSLocale preferredLanguages] firstObject];
    });
    return sLocalization;
}

+ (id)currentRegionCode {
    static NSString *sRegionCode = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sRegionCode = [[NSLocale currentLocale] countryCode];
    });
    return sRegionCode;
}

- (id)initWithPath:(id)path readOnly:(BOOL)readOnly retrievingExistingValues:(id)block {
    self = [super init];
    if (self) {
        _path = [path copy];
        _currentDBReference = 0;
        __atomic_store_n(&_allowedDBReference, 0, __ATOMIC_SEQ_CST);
        if (readOnly) {
            _readOnly = YES;
            __atomic_store_n(&_allowedDBReference, 1000, __ATOMIC_SEQ_CST);
        }
        _db_queue = dispatch_queue_create("LPStorage Database Queue", DISPATCH_QUEUE_SERIAL);
        _statement_cache = [[LPStorageStatementCache alloc] initWithQueue:_db_queue];

        void (^completion)(LPRoot *, LPRoot *, NSArray *) = [block copy];
        dispatch_async(_db_queue, ^{
            if ([self _createDatabaseAtPath:path failureReason:nil] &&
                [self _readInitalDatabaseStateFromPath:path isInitial:YES]) {
                completion(self->_launchpadRootPage, self->_launchpadOldVersionsPage, [self->_appSources allObjects]);
                return;
            }

            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_FAULT)) {
                os_log_fault(log, "Critical failure. LaunchPad changes will not be saved.");
            }
            LPReportDatabaseFailureTelemetry(-1, YES, NO);
            __atomic_store_n(&self->_allowedDBReference, 10000, __ATOMIC_SEQ_CST);

            self->_launchpadRootPage = [LPRoot new];
            [self->_launchpadRootPage setUuid:@"ROOTPAGE"];
            [self->_launchpadRootPage setStorage:self];

            self->_launchpadOldVersionsPage = [LPRoot new];
            [self->_launchpadOldVersionsPage setUuid:@"ROOTPAGE"];
            [self->_launchpadOldVersionsPage setStorage:self];

            completion(self->_launchpadRootPage, self->_launchpadOldVersionsPage, nil);
        });
    }
    return self;
}

- (void)dealloc {
    if (_db != NULL) {
        [_statement_cache clearStatements];
        sqlite3_close(_db);
        _db = NULL;
    }

    [_launchpadRootPage iterateChildren:^(LPItem *item, BOOL *stop) {
        [item setStorage:nil];
    }];
    [[_launchpadRootPage purgatory] iterateChildren:^(LPItem *item, BOOL *stop) {
        [item setStorage:nil];
    }];
    [_launchpadOldVersionsPage iterateChildren:^(LPItem *item, BOOL *stop) {
        [item setStorage:nil];
    }];
    [[_launchpadOldVersionsPage purgatory] iterateChildren:^(LPItem *item, BOOL *stop) {
        [item setStorage:nil];
    }];

    for (LPAppSource *source in _appSources) {
        [source setStorage:nil];
    }
}

- (void)invalidate {
    _invalidated = YES;
    __atomic_fetch_add(&_allowedDBReference, 1, __ATOMIC_SEQ_CST);
}

- (void)addBlockToDatabaseQueue:(id)block {
    if (_currentTransaction != nil) {
        [_currentTransaction addBlock:block];
        return;
    }
    NSString *txUUID = [self beginTransaction];
    [_currentTransaction addBlock:block];
    if (txUUID != nil) {
        [self commitTransaction:txUUID];
    }
}

- (id)beginTransaction {
    if (_currentTransaction != nil) {
        [[NSAssertionHandler currentHandler] handleFailureInMethod:_cmd
                                                            object:self
                                                              file:@"LPStorage.m"
                                                        lineNumber:520
                                                       description:@"startTransaction called while another transaction is active. This is invalid"];
    }
    _currentTransaction = [[LPStorageTransaction alloc] initWithDatabaseReference:_currentDBReference];
    return [_currentTransaction uuid];
}

- (void)commitTransaction:(id)uuid {
    int dbref = _currentDBReference;
    LPStorageTransaction *transaction = _currentTransaction;
    _currentTransaction = nil;

    if (uuid != nil && transaction != nil && [[transaction uuid] isEqualToString:uuid]) {
        dispatch_async(_db_queue, ^{
            int allowed = __atomic_load_n(&self->_allowedDBReference, __ATOMIC_SEQ_CST);
            if (dbref != allowed || [transaction dbref] != allowed || self->_db == NULL) {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_DEBUG)) {
                    os_log_debug(log, "Ignoring cancelled block");
                }
                return;
            }

            if (sqlite3_exec(self->_db, "BEGIN", NULL, NULL, NULL) == SQLITE_OK) {
                for (id blockObj in [transaction blocks]) {
                    void (^op)(void) = blockObj;
                    op();
                    if (self->_commitException != nil) {
                        break;
                    }
                }
                if (self->_commitException == nil) {
                    sqlite3_exec(self->_db, "COMMIT", NULL, NULL, NULL);
                }
            }

            if (self->_commitException != nil) {
                sqlite3_exec(self->_db, "ROLLBACK", NULL, NULL, NULL);
                NSString *reason = [self->_commitException description];
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "%{public}@", reason);
                }
                LPReportDatabaseFailureTelemetry([self->_commitException dbError], NO, NO);
                self->_commitException = nil;
                [self _recreateDatabaseWithReason:reason];
            }
        });
    } else {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Ignore transaction commit. The DB has been changed beneath us and the transaction has been removed.");
        }
    }
}

- (void)DEBUGsimulateDatabaseFailure:(BOOL)sync {
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
        os_log(log, "Simulating database failure.");
    }
    if (sync) {
        dispatch_sync(_db_queue, ^{
            [self _recreateDatabaseWithReason:@"Simulated DB Failure"];
        });
    } else {
        dispatch_async(_db_queue, ^{
            [self _recreateDatabaseWithReason:@"Simulated DB Failure"];
        });
    }
}

- (void)dropTransaction:(id)uuid {
    if (_currentTransaction != nil && [[_currentTransaction uuid] isEqualToString:uuid]) {
        _currentTransaction = nil;
    }
}

- (void)_markComplete {
    _initalSetupComplete = YES;
    int err = sqlite3_exec([self database], "DELETE from dbinfo WHERE key='setup_incomplete'", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "%{public}s: SQLite failure to mark setup complete. err=%d (%{public}s)",
                         "-[LPStorage _markComplete]", err, sqlite3_errmsg([self database]));
        }
        _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _markComplete]"
                                                                   lineNumber:634
                                                                     database:[self database]
                                                                          ret:err];
    }
}

- (void)markInitialSetupComplete {
    __weak LPStorage *weakSelf = self;
    [self addBlockToDatabaseQueue:^{
        LPStorage *strongSelf = weakSelf;
        [strongSelf _markComplete];
    }];
}

- (void)_updateLocalization:(id)localization {
    id existing = [self _getDBInfoValueForKey:@"localization"];
    sqlite3 *db = [self database];
    NSString *sql = nil;
    if (existing == nil) {
        sql = [NSString stringWithFormat:@"INSERT INTO dbinfo (key,value) VALUES ('%@','%@');\n", @"localization", localization];
    } else {
        sql = [NSString stringWithFormat:@"UPDATE dbinfo SET value='%@' WHERE key='%@';\n", localization, @"localization"];
    }
    int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "{public}%s: SQLite failure. err=%d (%{public}s)",
                         "-[LPStorage _updateLocalization:]", err, sqlite3_errmsg([self database]));
        }
        _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateLocalization:]"
                                                                   lineNumber:666
                                                                     database:[self database]
                                                                          ret:err];
    }
}

- (void)updateLocalization {
    NSString *loc = [LPStorage currentLocalization];
    if (loc != nil) {
        _localization = [loc copy];
        __weak LPStorage *weakSelf = self;
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _updateLocalization:loc];
        }];
    }
}

- (void)_updateRegionCode:(id)regionCode {
    id existing = [self _getDBInfoValueForKey:@"region_code"];
    sqlite3 *db = [self database];
    NSString *sql = nil;
    if (existing == nil) {
        sql = [NSString stringWithFormat:@"INSERT INTO dbinfo (key,value) VALUES ('%@','%@');\n", @"region_code", regionCode];
    } else {
        sql = [NSString stringWithFormat:@"UPDATE dbinfo SET value='%@' WHERE key='%@';\n", regionCode, @"region_code"];
    }
    int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "%{public}s: SQLite failure. err=%d (%{public}s)",
                         "-[LPStorage _updateRegionCode:]", err, sqlite3_errmsg([self database]));
        }
        _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateRegionCode:]"
                                                                   lineNumber:704
                                                                     database:[self database]
                                                                          ret:err];
    }
}

- (void)updateRegionCode {
    NSString *region = [LPStorage currentRegionCode];
    if (region != nil) {
        _regionCode = [region copy];
        __weak LPStorage *weakSelf = self;
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _updateRegionCode:region];
        }];
    }
}

- (void)setDBInfoValue:(id)value forKey:(id)key {
    __weak LPStorage *weakSelf = self;
    if (value == nil) {
        [_dbInfo removeObjectForKey:key];
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _removeDBInfoForKey:key];
        }];
    } else {
        BOOL existed = (_dbInfo[key] != nil);
        _dbInfo[key] = value;
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _setDBInfoValue:value forKey:key existed:existed];
        }];
    }
}

- (void)registerAppSourceWithStorage:(id)source {
    NSString *tableName = [source sourceTableName];
    __weak LPStorage *weakSelf = self;
    NSDictionary *creationDict = ([source storage] == nil) ? [source storageCreationDictionary] : nil;

    if ([source storage] == nil) {
        if (_appSources == nil) {
            _appSources = [[NSMutableSet alloc] initWithCapacity:0];
        }
        [_appSources addObject:source];
        [source setStorage:self];
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _insertRowIntoTable:tableName withProperties:creationDict];
        }];
    }
}

- (void)unregisterAppSourceWithStorage:(id)source {
    if ([source storage] == self) {
        NSString *tableName = [source sourceTableName];
        __weak LPStorage *weakSelf = self;
        [_appSources removeObject:source];
        [source setStorage:nil];
        [self addBlockToDatabaseQueue:^{
            LPStorage *strongSelf = weakSelf;
            [strongSelf _removeAppSource:[source uuid] fromTable:tableName];
        }];
    } else {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "%{public}s trying to remove %@ from LPStorage (%@) it isn't registered with",
                         "-[LPStorage unregisterAppSourceWithStorage:]", source, self);
        }
    }
}

- (BOOL)_recreateDatabaseWithReason:(id)reason {
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "Database is corrupt attempting to remove and recreate it");
    }

    if (_db != NULL) {
        [_statement_cache clearStatements];
        sqlite3_close(_db);
        _db = NULL;
    }

    __atomic_fetch_add(&_allowedDBReference, 1, __ATOMIC_SEQ_CST);

    if (![self _deleteOldDatabaseAtPath:[self path]]) {
        LPReportDatabaseFailureTelemetry(-1, YES, NO);
        if (os_log_type_enabled(log, OS_LOG_TYPE_FAULT)) {
            os_log_fault(log, "Fatal error. Database will not be written to anymore. No changes will be saved.");
        }
        return NO;
    }

    if (![self _createDatabaseAtPath:[self path] failureReason:reason]) {
        LPReportDatabaseFailureTelemetry(-1, YES, NO);
        if (os_log_type_enabled(log, OS_LOG_TYPE_FAULT)) {
            os_log_fault(log, "Fatal error. Database will not be written to anymore. No changes will be saved.");
        }
        return NO;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        LPRoot *rootSnapshot = [self->_launchpadRootPage snapshotForStorage:YES deepCopy:YES];
        LPRoot *oldVersionsSnapshot = [self->_launchpadOldVersionsPage snapshotForStorage:YES deepCopy:YES];
        NSMutableArray *sourceDicts = [NSMutableArray array];
        for (LPAppSource *source in self->_appSources) {
            [sourceDicts addObject:[source storageCreationDictionary]];
        }

        [[NSNotificationCenter defaultCenter] postNotificationName:LPAppStorageDatabaseResetdNotification object:self];
        self->_currentTransaction = nil;
        self->_currentDBReference = __atomic_load_n(&self->_allowedDBReference, __ATOMIC_SEQ_CST);

        dispatch_async(self->_db_queue, ^{
            NSString *rootUUID = [rootSnapshot uuid];
            NSString *oldVersUUID = [oldVersionsSnapshot uuid];

            int err = sqlite3_exec(self->_db, "BEGIN", NULL, NULL, NULL);
            if (err != SQLITE_OK) {
                self->_commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _recreateDatabaseWithReason:]_block_invoke_2"
                                                                                 lineNumber:863
                                                                                   database:self->_db
                                                                                        ret:err];
            }

            for (NSDictionary *sourceDict in sourceDicts) {
                [self _insertRowIntoTable:@"app_sources" withProperties:sourceDict];
                if (self->_commitException != nil) {
                    goto recreate_error;
                }
            }

            NSInteger idx = 0;
            for (LPItem *child in [rootSnapshot storageChildren]) {
                [child insertIntoStorage:self parent:rootUUID withOrder:idx];
                if (self->_commitException != nil) {
                    goto recreate_error;
                }
                idx++;
            }

            idx = 0;
            for (LPItem *child in [oldVersionsSnapshot storageChildren]) {
                [child insertIntoStorage:self parent:oldVersUUID withOrder:idx];
                if (self->_commitException != nil) {
                    goto recreate_error;
                }
                idx++;
            }

            if (self->_initalSetupComplete) {
                err = sqlite3_exec(self->_db, "DELETE from dbinfo WHERE key='setup_incomplete'", NULL, NULL, NULL);
                if (err != SQLITE_OK) {
                    self->_commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _recreateDatabaseWithReason:]_block_invoke_2"
                                                                                     lineNumber:897
                                                                                       database:self->_db
                                                                                            ret:err];
                }
            }

            err = sqlite3_exec(self->_db, "COMMIT", NULL, NULL, NULL);
            if (err != SQLITE_OK) {
                self->_commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _recreateDatabaseWithReason:]_block_invoke_2"
                                                                                 lineNumber:905
                                                                                   database:self->_db
                                                                                        ret:err];
            }
            return;

        recreate_error:;
            os_log_t errLog = LPLogSpringboard();
            if (os_log_type_enabled(errLog, OS_LOG_TYPE_ERROR)) {
                os_log_error(errLog, "%{public}@", self->_commitException);
            }
            LPReportDatabaseFailureTelemetry([self->_commitException dbError], NO, NO);
        });
    });

    return YES;
}

- (id)_dbInfo:(sqlite3 *)db failure:(id *)outFailure {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithCapacity:0];
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;
    int err = sqlite3_prepare_v2(db, "SELECT * FROM dbinfo", -1, &stmt, NULL);
    if (err == SQLITE_OK) {
        err = sqlite3_step(stmt);
        while (err == SQLITE_ROW) {
            NSString *key = LPColumnString(stmt, 0);
            id value = nil;
            switch (sqlite3_column_type(stmt, 1)) {
                case SQLITE_INTEGER:
                    value = @(sqlite3_column_int64(stmt, 1));
                    break;
                case SQLITE_FLOAT:
                    value = @(sqlite3_column_double(stmt, 1));
                    break;
                case SQLITE_TEXT:
                    value = LPColumnString(stmt, 1);
                    break;
                case SQLITE_BLOB: {
                    const void *bytes = sqlite3_column_blob(stmt, 1);
                    int len = sqlite3_column_bytes(stmt, 1);
                    value = [NSData dataWithBytes:bytes length:(NSUInteger)len];
                    break;
                }
                case SQLITE_NULL:
                    value = [NSNull null];
                    break;
                default:
                    break;
            }
            if (key != nil && value != nil) {
                info[key] = value;
            }
            err = sqlite3_step(stmt);
        }
        if (err == SQLITE_DONE) {
            goto done;
        }
        lineNum = 946;
    } else {
        lineNum = 927;
    }

    if (outFailure != NULL) {
        *outFailure = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _dbInfo:failure:]"
                                                              lineNumber:lineNum
                                                                database:db
                                                                     ret:err];
    }
    {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure in %{public}s lineNum=%d err=%d (%{public}s)",
                         "-[LPStorage _dbInfo:failure:]", lineNum, err, sqlite3_errmsg(db));
        }
    }
    info = nil;

done:
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
    if (info != nil && info[@"version"] == nil) {
        info[@"version"] = @4;
    }
    return info;
}

- (BOOL)_upgradeDBFromCab:(sqlite3 *)db fromVersion:(long long)version {
    NSMutableString *sql = [NSMutableString string];
    [sql appendString:@"BEGIN;\n"];

    BOOL clearedImages = NO;
    BOOL createdVersionRoot = NO;

    if (version < 5) {
        [sql appendString:
         @"CREATE TABLE widgets (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, storeid VARCHAR,category_id INTEGER, moddate REAL, bookmark BLOB);\n"
         @"CREATE TABLE widget_sources (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, bookmark BLOB, last_fsevent_id INTEGER, fsevent_uuid VARCHAR);"
         @"DROP TRIGGER item_deleted;\n"
         @"CREATE TRIGGER item_deleted AFTER DELETE ON items\n"
         @"BEGIN\n"
         @"\tDELETE FROM apps WHERE rowid=old.rowid;\n"
         @"\tDELETE FROM groups WHERE item_id=old.rowid;\n"
         @"\tDELETE FROM downloading_apps WHERE item_id=old.rowid;\n"
         @"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
         @"\tUPDATE items SET ordering = ordering - 1 WHERE old.parent_id = parent_id AND ordering > old.ordering;\n"
         @"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
         @"END;\n"
         @"CREATE TRIGGER widget_inserted AFTER INSERT ON items WHEN new.type = 6 OR new.type = 7\n"
         @"BEGIN\n"
         @"\tINSERT INTO image_cache VALUES (new.rowid,0,0,NULL,NULL);\n"
         @"END;\n"
         @"CREATE TRIGGER widget_deleted AFTER DELETE ON items WHEN old.type = 6 OR old.type = 7\n"
         @"BEGIN\n"
         @"\tDELETE FROM image_cache WHERE item_id=old.rowid;\n"
         @"END;\n"
         @"INSERT INTO items (uuid,parent_id,type, ordering) VALUES ('ROOTPAGE_DB',0, 1, 0);\n"
         @"INSERT INTO groups (item_id) VALUES ( last_insert_rowid() );\n"
         @"INSERT INTO dbinfo (key,value) VALUES ('dashboard_root',(SELECT rowid FROM items WHERE uuid='ROOTPAGE_DB'));\n"
         @"INSERT INTO dbinfo (key,value) VALUES ('launchpad_root',(SELECT rowid FROM items WHERE uuid='ROOTPAGE'));\n"
         @"INSERT INTO items (uuid,parent_id,type, ordering) VALUES ('HOLDINGPAGE_DB',(SELECT rowid FROM items WHERE uuid='ROOTPAGE_DB'), 3, 0);\n"
         @"INSERT INTO groups (item_id) VALUES (last_insert_rowid());\n"];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('version',%d);", 13];
    }

    if (version <= 5) {
        [sql appendString:@"UPDATE image_cache SET size_big=0, size_mini=0, image_data=NULL, image_data_mini=NULL;\n"];
        [sql appendFormat:@"UPDATE dbinfo SET value=%d WHERE key='compatibleVersion';\n", 6];
        clearedImages = YES;
    }

    if (version == 6) {
        [sql appendString:
         @"DROP TRIGGER item_deleted;\n"
         @"CREATE TRIGGER item_deleted AFTER DELETE ON items\n"
         @"BEGIN\n"
         @"\tDELETE FROM apps WHERE rowid=old.rowid;\n"
         @"\tDELETE FROM groups WHERE item_id=old.rowid;\n"
         @"\tDELETE FROM downloading_apps WHERE item_id=old.rowid;\n"
         @"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
         @"\tUPDATE items SET ordering = ordering - 1 WHERE old.parent_id = parent_id AND ordering > old.ordering;\n"
         @"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
         @"END;\n\n"];
    }

    if (version < 8) {
        [sql appendString:
         @"INSERT INTO items (uuid,parent_id,type, ordering) VALUES ('ROOTPAGE_VERS',0, 1, 0);\n"
         @"INSERT INTO groups (item_id) VALUES ( last_insert_rowid() );\n"
         @"INSERT INTO dbinfo (key,value) VALUES ('launchpad_version_root',(SELECT rowid FROM items WHERE uuid='ROOTPAGE_VERS'));\n"];
        _launchpadOldVersionRootID = NSNotFound;
        createdVersionRoot = YES;
    }

    if (version < 9 && !clearedImages) {
        [sql appendString:@"UPDATE image_cache SET size_big=0, size_mini=0, image_data=NULL, image_data_mini=NULL;\n"];
    }

    [sql appendFormat:@"UPDATE dbinfo SET value=%d WHERE key='version';\n", 9];
    [sql appendString:@"END;\n"];

    int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (createdVersionRoot && err == SQLITE_OK) {
        sqlite3_stmt *stmt = NULL;
        int prepErr = sqlite3_prepare_v2(db, "SELECT rowid FROM items WHERE uuid='ROOTPAGE_VERS'", -1, &stmt, NULL);
        if (prepErr == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) {
            _launchpadOldVersionRootID = (unsigned long long)sqlite3_column_int64(stmt, 0);
        }
        if (stmt != NULL) {
            sqlite3_finalize(stmt);
        }
        if (_launchpadOldVersionRootID != NSNotFound) {
            return YES;
        }
        err = SQLITE_NOTFOUND;
    } else if (err == SQLITE_OK) {
        return YES;
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s. err=%d (%{public}s)",
                     "-[LPStorage _upgradeDBFromCab:fromVersion:]", err, sqlite3_errmsg(db));
    }
    return NO;
}

- (BOOL)_moveGroupItemsToPageFromGroup:(long long)groupID db:(sqlite3 *)db {
    NSString *uuid = LPCreateUUIDString();
    int lineNum = 0;
    NSString *sql = [NSString stringWithFormat:@"INSERT INTO items (uuid, type, parent_id) VALUES (\"%@\", %ld, 0)", uuid, (long)3];
    int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1122;
        goto error;
    }

    sqlite3_int64 pageID = sqlite3_last_insert_rowid(db);
    sql = [NSString stringWithFormat:@"INSERT INTO groups (item_id) VALUES (%lld)", pageID];
    err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1128;
        goto error;
    }

    sql = [NSString stringWithFormat:@"UPDATE items set parent_id=%llu WHERE parent_id=%llu",
           (unsigned long long)pageID, (unsigned long long)groupID];
    err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1138;
        goto error;
    }

    sql = [NSString stringWithFormat:@"UPDATE items SET parent_id=%llu, ordering=0 WHERE rowid=%llu",
           (unsigned long long)groupID, (unsigned long long)pageID];
    err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1148;
        goto error;
    }

    sql = [NSString stringWithFormat:@"UPDATE items SET ordering=0 WHERE rowid=%llu", (unsigned long long)pageID];
    err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1152;
        goto error;
    }

    return YES;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s. lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _moveGroupItemsToPageFromGroup:db:]", lineNum, err, sqlite3_errmsg(db));
    }
    return NO;
}

- (BOOL)_upgradeGroupsToHavePages:(sqlite3 *)db {
    sqlite3_stmt *stmt = NULL;
    NSString *query = nil;
    int lineNum = 0;

    int err = sqlite3_exec(db, "BEGIN", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1174;
        goto log_error;
    }

    query = @"DROP TRIGGER update_item_parent;\n"
             @"CREATE TRIGGER update_item_parent AFTER UPDATE OF parent_id ON items WHEN 0 == (SELECT value FROM dbinfo WHERE key='ignore_items_update_triggers')\n"
             @"BEGIN\n"
             @"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
             @"\tUPDATE items SET ordering = (SELECT ifnull(MAX(ordering),0)+1 FROM items WHERE parent_id=new.parent_id AND ROWID!=old.rowid) WHERE ROWID=old.rowid;\n"
             @"\tUPDATE items SET ordering = ordering - 1 WHERE parent_id = old.parent_id and ordering > old.ordering;\n"
             @"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
             @"END;";
    err = sqlite3_exec(db, [query UTF8String], NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1193;
        goto rollback;
    }

    err = sqlite3_exec(db, "\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1199;
        goto rollback;
    }

    query = [NSString stringWithFormat:@"SELECT groups.item_id FROM groups JOIN items ON groups.rowid=items.rowid WHERE items.type=%ld", (long)2];
    err = sqlite3_prepare_v2(db, [query UTF8String], -1, &stmt, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1206;
        goto rollback;
    }

    err = sqlite3_step(stmt);
    while (err == SQLITE_ROW) {
        sqlite3_int64 groupID = sqlite3_column_int64(stmt, 0);
        if (![self _moveGroupItemsToPageFromGroup:groupID db:db]) {
            err = SQLITE_ROW;
            lineNum = 1216;
            goto rollback;
        }
        err = sqlite3_step(stmt);
    }

    if (err != SQLITE_DONE) {
        lineNum = 1229;
        goto rollback;
    }

    err = sqlite3_exec(db, "\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 1233;
        goto rollback;
    }

    {
        NSString *verSQL = [NSString stringWithFormat:@"UPDATE dbinfo SET value=%d WHERE key='version';", 10];
        err = sqlite3_exec(db, [verSQL UTF8String], NULL, NULL, NULL);
        if (err != SQLITE_OK) {
            lineNum = 1239;
            goto rollback;
        }
    }

    {
        NSString *compatSQL = [NSString stringWithFormat:@"UPDATE dbinfo SET value=%d WHERE key='compatibleVersion';", 10];
        err = sqlite3_exec(db, [compatSQL UTF8String], NULL, NULL, NULL);
        if (err != SQLITE_OK) {
            lineNum = 1243;
            goto rollback;
        }
    }

    err = sqlite3_exec(db, "COMMIT", NULL, NULL, NULL);
    if (err == SQLITE_OK) {
        if (stmt != NULL) {
            sqlite3_finalize(stmt);
        }
        return YES;
    }
    lineNum = 1246;

rollback:
    sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);

log_error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in _upgradeGroupsToHavePages for query %@ lineNum=%d err=%d (%{public}s)",
                     query, lineNum, err, sqlite3_errmsg(db));
    }
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
    return NO;
}

- (BOOL)_upgradeDB:(sqlite3 *)db fromVersion:(long long)version {
    if (version < 9) {
        if (![self _upgradeDBFromCab:db fromVersion:version]) {
            return NO;
        }
        sqlite3_exec(db, "PRAGMA journal_mode = WAL", NULL, NULL, NULL);
        [self _upgradeGroupsToHavePages:db];
    } else if (version == 9) {
        sqlite3_exec(db, "PRAGMA journal_mode = WAL", NULL, NULL, NULL);
        [self _upgradeGroupsToHavePages:db];
    }

    NSMutableString *sql = [NSMutableString string];
    [sql appendString:@"BEGIN;\n"];

    if (version < 11) {
        [sql appendString:@"UPDATE image_cache SET size_big=0, size_mini=0, image_data=NULL, image_data_mini=NULL;\n"];
    }
    if (version <= 11) {
        [sql appendFormat:@"DELETE FROM app_sources; DELETE FROM widget_sources;\n"];
    }
    if (version <= 12) {
        [sql appendString:@"DELETE FROM items WHERE type=6; DELETE FROM items WHERE uuid='ROOTPAGE_DB'; DELETE FROM items WHERE uuid='HOLDINGPAGE_DB';"];
        [sql appendString:
         @"DROP TRIGGER item_deleted;\n"
         @"CREATE TRIGGER item_deleted AFTER DELETE ON items\n"
         @"BEGIN\n"
         @"\tDELETE FROM apps WHERE rowid=old.rowid;\n"
         @"\tDELETE FROM groups WHERE item_id=old.rowid;\n"
         @"\tDELETE FROM downloading_apps WHERE item_id=old.rowid;\n"
         @"\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n"
         @"\tUPDATE items SET ordering = ordering - 1 WHERE old.parent_id = parent_id AND ordering > old.ordering;\n"
         @"\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n"
         @"END;\n\n"];
        [sql appendFormat:@"DROP TABLE widgets; DROP TABLE widget_sources; DROP TRIGGER widget_inserted; DROP TRIGGER widget_deleted;"];
    }

    [sql appendFormat:@"UPDATE dbinfo SET value=%d WHERE key='version';\n", 13];
    [sql appendString:@"END;\n"];

    int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
    if (err == SQLITE_OK) {
        return sqlite3_exec(db, "VACUUM;\n", NULL, NULL, NULL) == SQLITE_OK;
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s. err=%d (%{public}s)",
                     "-[LPStorage _upgradeDB:fromVersion:]", err, sqlite3_errmsg(db));
    }
    return NO;
}

- (BOOL)_deleteOldDatabaseAtPath:(id)path {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *folder = [path stringByDeletingLastPathComponent];
    NSError *error = nil;
    if (![fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:&error]) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "unable to create db folder, error = %{public}@", error);
        }
        return NO;
    }

    // The parent directory also contains the single-instance lock. Remove only
    // SQLite's database files so recovery cannot unlink the lock inode held by
    // this process (which would let a second Launchpad start concurrently).
    BOOL removedAll = YES;
    for (NSString *suffix in @[@"", @"-wal", @"-shm", @"-journal"]) {
        NSString *file = [path stringByAppendingString:suffix];
        if (![fm fileExistsAtPath:file]) continue;
        NSError *removeError = nil;
        if (![fm removeItemAtPath:file error:&removeError]) {
            removedAll = NO;
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "unable to remove old database file %{public}@, error = %{public}@",
                             file, removeError);
            }
        }
    }
    return removedAll;
}

- (BOOL)_createDatabaseAtPath:(id)path failureReason:(id)failureReason {
    if (path == nil) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Nil db path!");
        }
        return NO;
    }

    const char *cPath = [path UTF8String];
    struct stat st;
    int statRet = stat(cPath, &st);
    sqlite3 *db = NULL;

    if (_readOnly) {
        int openErr = sqlite3_open_v2(cPath, &db, SQLITE_OPEN_READONLY, NULL);
        if (openErr != SQLITE_OK) {
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "Failed to create read the db %@.", path);
            }
            return NO;
        }
    } else {
        int openErr = sqlite3_open_v2(cPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
        if (openErr != SQLITE_OK) {
            os_log_t log = LPLogSpringboard();
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "Failed to open/create db at %@. err = %d", path, openErr);
            }
            NSFileManager *fm = [NSFileManager defaultManager];
            if ([fm fileExistsAtPath:path] && [self _deleteOldDatabaseAtPath:path]) {
                NSString *reason = [NSString stringWithFormat:@"%s:%d: Database failed. sqlite3_open returned %d",
                                    "-[LPStorage _createDatabaseAtPath:failureReason:]", 1391, openErr];
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "Failed to open database. %d. Recreating", openErr);
                }
                return [self _createDatabaseAtPath:path failureReason:reason];
            }
            if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                os_log_error(log, "Failed to create db at %@.", path);
            }
            return NO;
        }
    }

    if (statRet == 0) {
        if (LPDockPrefBool(@"trace-lp-database", NO)) {
            sqlite3_trace_v2(db, SQLITE_TRACE_STMT | SQLITE_TRACE_CLOSE, LPStorageTraceCallback, NULL);
            sqlite3_create_function(db, "LPDEBUG", -1, SQLITE_ANY, NULL, LPStorageDebugSQLFunction, NULL, NULL);
        }

        LPDatabaseException *failure = nil;
        NSDictionary *info = [self _dbInfo:db failure:&failure];
        NSInteger version = [info[@"version"] integerValue];
        NSInteger compatibleVersion = [info[@"compatibleVersion"] integerValue];
        BOOL setupIncomplete = [info[@"setup_incomplete"] boolValue];
        BOOL appsManaged = [info[@"apps_managed"] boolValue];
        NSString *localization = info[@"localization"];
        NSString *regionCode = info[@"region_code"];
        NSString *build = info[@"build"];

        BOOL valid = NO;
        if (failure == nil && info != nil) {
            if (compatibleVersion < 4 || compatibleVersion > 13) {
                LPReportDatabaseFailureTelemetry(17, NO, NO);
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "LP Database incompatible with current software. DB compatible with version %ld. We can only read %d through %d",
                                 (long)compatibleVersion, 4, 13);
                }
            } else if (version < 13) {
                BOOL upgraded = [self _upgradeDB:db fromVersion:version];
                failure = nil;
                info = [self _dbInfo:db failure:&failure];
                if (failure == nil && upgraded) {
                    valid = YES;
                }
            } else if (setupIncomplete) {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "Database in an incomplete state.");
                }
                LPReportDatabaseFailureTelemetry(0, NO, YES);
            } else {
                valid = YES;
            }
        } else {
            LPReportDatabaseFailureTelemetry([failure dbError], NO, NO);
        }

        if (valid) {
            id rootVal = info[@"launchpad_root"] ?: @0;
            id versRootVal = info[@"launchpad_version_root"];
            _launchpadRootID = (unsigned long long)[rootVal integerValue];
            _launchpadOldVersionRootID = (versRootVal != nil) ? (unsigned long long)[versRootVal integerValue] : NSNotFound;

            if (appsManaged) {
                valid = NO;
            } else {
                _localization = localization;
                _regionCode = regionCode;
                _build = build;
                _dbInfo = [info mutableCopy];
                _initalSetupComplete = !setupIncomplete;
            }
        }

        if (!valid) {
            if (appsManaged) {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
                    os_log(log, "Switching LaunchPad from Simple Finder.");
                }
            }
            if (db != NULL) {
                [_statement_cache clearStatements];
                sqlite3_close(db);
            }
            if (!_readOnly && [self _deleteOldDatabaseAtPath:path]) {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "Database failure. %{public}@", failure);
                }
                return [self _createDatabaseAtPath:path failureReason:[failure description]];
            }
            return NO;
        }
    } else {
        if (sqlite3_exec(db, "PRAGMA journal_mode = WAL", NULL, NULL, NULL) != SQLITE_OK) {
            return NO;
        }

        NSMutableString *sql = [NSMutableString stringWithUTF8String:kLPCreateDatabaseSchemaSQL];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('compatibleVersion',%d);\n", 6];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('version',%d);\n", 13];

        NSDictionary *sysVer = CFBridgingRelease(_CFCopySystemVersionDictionary());
        if (sysVer != nil) {
            _build = sysVer[(__bridge NSString *)_kCFSystemVersionBuildVersionKey];
        }
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('%@','%@');\n", @"build", _build ?: @"NULL"];

        _localization = [[LPStorage currentLocalization] copy];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('%@','%@');\n", @"localization", _localization ?: @""];

        _regionCode = [[LPStorage currentRegionCode] copy];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('%@','%@');\n", @"region_code", _regionCode ?: @""];

        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('curateListVersionLP','%d');\n", 1];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('excludeListVersionLP','%d');\n", 3];
        [sql appendFormat:@"INSERT INTO dbinfo (key,value) VALUES ('includeAsGameListVersionLP','%d');\n", 1];

        _launchpadRootID = 1;
        _launchpadOldVersionRootID = 5;
        [sql appendString:@"COMMIT;\n"];

        if (LPDockPrefBool(@"trace-lp-database", NO)) {
            sqlite3_trace_v2(db, SQLITE_TRACE_STMT | SQLITE_TRACE_CLOSE, LPStorageTraceCallback, NULL);
            sqlite3_create_function(db, "LPDEBUG", -1, SQLITE_ANY, NULL, LPStorageDebugSQLFunction, NULL, NULL);
        }

        int err = sqlite3_exec(db, [sql UTF8String], NULL, NULL, NULL);
        if (err != SQLITE_OK) {
            NSLog(@"Unable to initialize new database %d. (%s)", err, sqlite3_errmsg(db));
            sqlite3_close(db);
            return NO;
        }
    }

    _db = db;
    if (failureReason != nil) {
        [self _setDBInfoValue:failureReason forKey:@"failureReason" existed:NO];
        [self _setDBInfoValue:[[NSDate date] description] forKey:@"failureLastDate" existed:NO];
    }
    return YES;
}

- (void)_readAppSourcesFromDBForType:(long long)type {
    NSMutableArray *sources = [NSMutableArray array];
    NSMutableArray *badSources = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    NSString *tableName = nil;
    int err = 0;
    int lineNum = 0;

    if (type == 4) {
        tableName = @"app_sources";
        NSString *sql = [NSString stringWithFormat:@"SELECT uuid,flags,last_fsevent_id,fsevent_uuid FROM %@", tableName];
        err = [_statement_cache statmentWithNSString:sql database:[self database] statement:&stmt];
        if (err == SQLITE_OK) {
            err = sqlite3_step(stmt);
            while (err == SQLITE_ROW) {
                LPAppSource *source = [[LPAppSource alloc] initWithSQLStatement:stmt];
                if (source != nil) {
                    [source setStorage:self];
                    [sources addObject:source];
                }
                err = sqlite3_step(stmt);
            }
            if (err == SQLITE_DONE) {
                goto finish;
            }
            lineNum = 1746;
        } else {
            lineNum = 1726;
        }
    } else {
        lineNum = 1719;
    }

    {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure in createAppSources in table %{public}@ lineNum=%d err=%d (%{public}s)",
                         tableName, lineNum, err, sqlite3_errmsg([self database]));
        }
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _readAppSourcesFromDBForType:]"
                                                               lineNumber:1750
                                                                 database:_db
                                                                      ret:err];

finish:
    if ([badSources count] != 0) {
        [self _cleanupBadSources:badSources fromTable:tableName];
    }
    if (_appSources == nil) {
        _appSources = [[NSMutableSet alloc] initWithArray:sources];
    } else {
        [_appSources addObjectsFromArray:sources];
    }
}

- (void)_cleanupBadSources:(id)sources fromTable:(id)table {
    sqlite3_stmt *stmt = NULL;
    NSString *sql = [NSString stringWithFormat:@"DELETE FROM %@ WHERE uuid=?", table];
    int err = [_statement_cache statmentWithNSString:sql database:_db statement:&stmt];
    if (err == SQLITE_OK) {
        for (LPAppSource *source in sources) {
            LPBindNSString(stmt, 1, [source uuid]);
            err = sqlite3_step(stmt);
            if (err != SQLITE_DONE) {
                goto error;
            }
            sqlite3_reset(stmt);
        }
        return;
    }

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "Failed: DELETE some bad sources from %{public}@. %d(%{public}s).",
                     table, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _cleanupBadSources:fromTable:]"
                                                               lineNumber:1795
                                                                 database:_db
                                                                      ret:err];
}

- (void)_readAllCategories {
    sqlite3_stmt *stmt = NULL;
    _categories = [NSMapTable new];
    int lineNum = 0;

    int err = [_statement_cache statementWithString:(char *)"SELECT * FROM categories"
                                           database:[self database]
                                          statement:&stmt];
    if (err == SQLITE_OK) {
        err = sqlite3_step(stmt);
        while (err == SQLITE_ROW) {
            NSNumber *catID = @(sqlite3_column_int64(stmt, 0));
            const unsigned char *utiText = sqlite3_column_text(stmt, 1);
            if (utiText != NULL) {
                NSString *uti = LPInternString([NSString stringWithUTF8String:(const char *)utiText]);
                [_categories setObject:catID forKey:uti];
            }
            err = sqlite3_step(stmt);
        }
        if (err == SQLITE_DONE) {
            return;
        }
        lineNum = 1829;
    } else {
        lineNum = 1808;
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _readAllCategories]", lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _readAllCategories]"
                                                               lineNumber:1834
                                                                 database:_db
                                                                      ret:err];
}

- (BOOL)_readInitalDatabaseStateFromPath:(id)path isInitial:(BOOL)isInitial {
    NSString *failureReason = nil;
    @try {
        [self _readAllCategories];
        _appSources = nil;
        [self _readAppSourcesFromDBForType:4];
        [self _readAllItemObjects];
        [self _doDatabaseValidation];
        return YES;
    } @catch (NSException *exception) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "Exception: %{public}@", exception);
        }
        if ([exception isKindOfClass:[LPDatabaseException class]]) {
            LPReportDatabaseFailureTelemetry([(LPDatabaseException *)exception dbError], NO, NO);
        } else {
            LPReportDatabaseFailureTelemetry(1000, NO, NO);
        }
        failureReason = [exception description];
    }

    if (isInitial) {
        _commitException = nil;
        _appSources = nil;
        _categories = nil;
        if (_db != NULL) {
            [_statement_cache clearStatements];
            sqlite3_close(_db);
            _db = NULL;
        }
        if ([self _deleteOldDatabaseAtPath:path] &&
            [self _createDatabaseAtPath:path failureReason:failureReason]) {
            return [self _readInitalDatabaseStateFromPath:path isInitial:NO];
        }
    }
    return NO;
}

- (BOOL)_addPagesToGroups {
    return NO;
}

- (id)_getDBInfoValueForKey:(id)key {
    sqlite3_stmt *stmt = NULL;
    NSString *result = nil;
    NSString *sql = [NSString stringWithFormat:@"SELECT value FROM dbinfo WHERE key='%@'", key];
    int err = sqlite3_prepare_v2([self database], [sql UTF8String], -1, &stmt, NULL);
    if (err == SQLITE_OK) {
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            result = LPColumnString(stmt, 0);
        }
    }
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
    return result;
}

- (BOOL)_setDBInfoValue:(id)value forKey:(id)key existed:(BOOL)existed {
    sqlite3_stmt *stmt = NULL;
    const char *sql = existed ? "UPDATE dbinfo SET value=? WHERE key=?;" : "INSERT INTO dbinfo (value,key) VALUES (?,?);";
    int lineNum = 0;

    int err = [_statement_cache statementWithString:(char *)sql database:_db statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 1945;
        goto error;
    }
    err = LPBindObject(stmt, 1, value);
    if (err != SQLITE_OK) {
        lineNum = 1948;
        goto error;
    }
    err = LPBindNSString(stmt, 2, key);
    if (err != SQLITE_OK) {
        lineNum = 1951;
        goto error;
    }
    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return YES;
    }
    lineNum = 1957;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _setDBInfoValue:forKey:existed:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _setDBInfoValue:forKey:existed:]"
                                                               lineNumber:1962
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (void)_removeDBInfoForKey:(id)key {
    sqlite3_stmt *stmt = NULL;
    NSString *sql = [NSString stringWithFormat:@"DELETE from dbinfo WHERE key='%@'", key];
    if (sqlite3_prepare_v2([self database], [sql UTF8String], -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_step(stmt);
    }
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
}

- (long long)_insertRowIntoTable:(id)table withProperties:(id)properties {
    sqlite3_stmt *stmt = NULL;
    NSMutableString *sql = [NSMutableString string];
    NSArray *keys = [properties allKeys];

    [sql appendFormat:@"INSERT INTO %@ (", table];
    BOOL first = YES;
    for (NSString *key in keys) {
        if (!first) {
            [sql appendString:@","];
        }
        [sql appendFormat:@"%@", key];
        first = NO;
    }
    [sql appendString:@") VALUES ("];
    for (NSUInteger i = 0; i < [keys count]; i++) {
        [sql appendString:(i == 0 ? @"?" : @",?")];
    }
    [sql appendString:@");"];

    int lineNum = 0;
    int err = [_statement_cache statmentWithNSString:sql database:_db statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2040;
        goto error;
    }

    {
        int bindIdx = 1;
        for (NSString *key in keys) {
            err = LPBindObject(stmt, bindIdx, properties[key]);
            if (err != SQLITE_OK) {
                os_log_t log = LPLogSpringboard();
                if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                    os_log_error(log, "Failed to bind key=%{public}@ value=%@ during UPDATE of %{public}@. All Properties %@.",
                                 key, properties[key], table, properties);
                }
                lineNum = 2050;
                goto error;
            }
            bindIdx++;
        }
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return sqlite3_last_insert_rowid([self database]);
    }
    lineNum = 2060;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _insertRowIntoTable:withProperties:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _insertRowIntoTable:withProperties:]"
                                                               lineNumber:2067
                                                                 database:[self database]
                                                                      ret:err];
    return 0;
}

- (id)_dictionaryForItem:(id)item properties:(id)properties {
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithCapacity:[properties count]];
    for (NSString *prop in properties) {
        NSString *col = [item storageColumnForProperty:prop];
        id val = [item valueForKey:prop];
        if (val == nil) {
            val = [NSNull null];
        }
        dict[col] = val;
    }
    return dict;
}

- (BOOL)_insertItem:(id)item properties:(id)properties itemID:(long long)itemID {
    NSMutableDictionary *dict = [self _dictionaryForItem:item properties:properties];
    dict[@"item_id"] = @(itemID);
    NSString *table = [item storageTable];
    return [self _insertRowIntoTable:table withProperties:dict] != 0;
}

- (long long)_insertItem:(id)item intoParent:(id)parentUUID withOrder:(long long)order {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;
    long long itemID = 0;

    int err = [_statement_cache statementWithString:(char *)"INSERT INTO items (uuid,flags,type,parent_id) VALUES (?, ?, ?, (SELECT rowid FROM items WHERE uuid=?))"
                                           database:_db
                                          statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2113;
        goto error;
    }

    err = LPBindNSString(stmt, 1, [item uuid]);
    if (err != SQLITE_OK) {
        lineNum = 2117;
        goto error;
    }

    err = sqlite3_bind_int64(stmt, 2, (sqlite3_int64)[item flags]);
    if (err != SQLITE_OK) {
        lineNum = 2121;
        goto error;
    }

    err = sqlite3_bind_int(stmt, 3, (int)[item storageType]);
    if (err != SQLITE_OK) {
        lineNum = 2125;
        goto error;
    }

    err = LPBindNSString(stmt, 4, parentUUID);
    if (err != SQLITE_OK) {
        lineNum = 2128;
        goto error;
    }

    err = sqlite3_step(stmt);
    if (err != SQLITE_DONE) {
        lineNum = 2134;
        goto error;
    }

    itemID = sqlite3_last_insert_rowid(_db);

    err = [_statement_cache statementWithString:(char *)"UPDATE items SET ordering=? WHERE rowid=?"
                                       database:_db
                                      statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2141;
        goto error;
    }

    sqlite3_bind_int64(stmt, 1, order);
    sqlite3_bind_int64(stmt, 2, itemID);
    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return itemID;
    }
    lineNum = 2154;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _insertItem:intoParent:withOrder:]", (id)nil, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _insertItem:intoParent:withOrder:]"
                                                               lineNumber:2159
                                                                 database:[self database]
                                                                      ret:err];
    return itemID;
}

- (BOOL)_updateItem:(id)item withColumnValues:(id)columnValues {
    sqlite3_stmt *stmt = NULL;
    NSMutableString *sql = [NSMutableString string];
    [sql appendFormat:@"UPDATE %@ SET ", [item storageTable]];

    BOOL first = YES;
    for (NSString *key in columnValues) {
        if (!first) {
            [sql appendString:@", "];
        }
        [sql appendFormat:@"%@=?", key];
        first = NO;
    }
    [sql appendString:@" WHERE item_id IN (SELECT rowid FROM items WHERE uuid=?);"];

    int lineNum = 0;
    int err = [_statement_cache statmentWithNSString:sql database:_db statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2196;
        goto error;
    }

    {
        int bindIdx = 1;
        for (NSString *key in columnValues) {
            err = LPBindObject(stmt, bindIdx, columnValues[key]);
            if (err != SQLITE_OK) {
                NSLog(@"Failed to bind key=%@ value=%@ during UPDATE of %@",
                      key, columnValues[key], [item storageTable]);
                lineNum = 2206;
                goto error;
            }
            bindIdx++;
        }

        err = LPBindNSString(stmt, bindIdx, [item uuid]);
        if (err != SQLITE_OK) {
            lineNum = 2213;
            goto error;
        }
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return YES;
    }
    lineNum = 2220;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateItem:withColumnValues:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateItem:withColumnValues:]"
                                                               lineNumber:2225
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (BOOL)_updateItem:(id)item withItemProperties:(id)properties {
    NSDictionary *dict = [self _dictionaryForItem:item properties:properties];
    return [self _updateItem:item withColumnValues:dict];
}

- (BOOL)_updateItem:(id)item order:(unsigned long long)order {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;

    int err = [_statement_cache statementWithString:(char *)"UPDATE items SET ordering=? WHERE uuid=?"
                                           database:_db
                                          statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2243;
        goto error;
    }

    err = sqlite3_bind_int64(stmt, 1, (sqlite3_int64)order);
    if (err != SQLITE_OK) {
        lineNum = 2246;
        goto error;
    }

    err = LPBindNSString(stmt, 2, [item uuid]);
    if (err != SQLITE_OK) {
        lineNum = 2249;
        goto error;
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return YES;
    }
    lineNum = 2256;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateItem:order:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateItem:order:]"
                                                               lineNumber:2261
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (BOOL)_updateItem:(id)item parent:(id)parentUUID order:(unsigned long long)order {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;

    int err = [_statement_cache statementWithString:(char *)"UPDATE items SET ordering=NULL, parent_id=(SELECT rowid FROM items WHERE uuid=?) WHERE uuid=?"
                                           database:_db
                                          statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2275;
        goto error;
    }

    err = LPBindNSString(stmt, 1, parentUUID);
    if (err != SQLITE_OK) {
        lineNum = 2278;
        goto error;
    }

    err = LPBindNSString(stmt, 2, [item uuid]);
    if (err != SQLITE_OK) {
        lineNum = 2281;
        goto error;
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        [self _updateItem:item order:order];
        return YES;
    }
    lineNum = 2287;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateItem:parent:order:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateItem:parent:order:]"
                                                               lineNumber:2295
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (BOOL)_updateFlagsForItem:(id)item {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;

    int err = [_statement_cache statementWithString:(char *)"UPDATE items SET flags=? WHERE uuid=?"
                                           database:_db
                                          statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2308;
        goto error;
    }

    err = sqlite3_bind_int64(stmt, 1, (sqlite3_int64)[item flags]);
    if (err != SQLITE_OK) {
        lineNum = 2311;
        goto error;
    }

    err = LPBindNSString(stmt, 2, [item uuid]);
    if (err != SQLITE_OK) {
        lineNum = 2314;
        goto error;
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return YES;
    }
    lineNum = 2321;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateFlagsForItem:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateFlagsForItem:]"
                                                               lineNumber:2326
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (void)_removeItem:(id)item {
    sqlite3_stmt *stmt = NULL;
    int err = [_statement_cache statementWithString:(char *)"DELETE FROM items WHERE uuid=?"
                                           database:_db
                                          statement:&stmt];
    if (err == SQLITE_OK) {
        LPBindNSString(stmt, 1, [item uuid]);
        err = sqlite3_step(stmt);
        if (err == SQLITE_DONE) {
            return;
        }
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "Failed: DELETE FROM items WHERE uuid=%@ %d(%{public}s)",
                     [item uuid], err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _removeItem:]"
                                                               lineNumber:2352
                                                                 database:[self database]
                                                                      ret:err];
}

- (id)_categoryIDForCategoryUTI:(id)uti {
    if (uti == nil) {
        return nil;
    }
    NSNumber *catID = [_categories objectForKey:uti];
    if (catID == nil) {
        long long rowid = [self _insertRowIntoTable:@"categories" withProperties:@{ @"uti": uti }];
        if (rowid != 0) {
            catID = @(rowid);
            [_categories setObject:catID forKey:uti];
        }
    }
    return catID;
}

- (void)_loadItemWithQuery:(id)query withClass:(Class)cls intoTable:(id)table {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;

    int err = sqlite3_prepare_v2([self database], [query UTF8String], -1, &stmt, NULL);
    if (err == SQLITE_OK) {
        err = sqlite3_step(stmt);
        while (err == SQLITE_ROW) {
            int col = 1;
            sqlite3_int64 rowid = sqlite3_column_int64(stmt, 0);
            LPItem *item = [[cls alloc] initWithSQLStatement:stmt withColumn:&col];
            if (item == nil) {
                err = SQLITE_ROW;
                lineNum = 2407;
                goto error;
            }
            [item setStorage:self];
            [table setObject:item forKey:@(rowid)];
            err = sqlite3_step(stmt);
        }
        if (err == SQLITE_DONE) {
            goto cleanup;
        }
        lineNum = 2421;
    } else {
        lineNum = 2394;
    }

error:
    {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure in _loadItemWithStatement for query %@ lineNum=%d err=%d (%{public}s)",
                         query, lineNum, err, sqlite3_errmsg([self database]));
        }
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _loadItemWithQuery:withClass:intoTable:]"
                                                               lineNumber:2426
                                                                 database:[self database]
                                                                      ret:err];

cleanup:
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
}

- (void)_loadChildRelationshipsWithItems:(id)items {
    sqlite3_stmt *stmt = NULL;
    NSMutableSet *badContainers = [NSMutableSet set];
    NSMapTable *fixups = nil;
    int lineNum = 0;

    int err = sqlite3_prepare_v2([self database],
                                 "SELECT ROWID,parent_id, ordering FROM items ORDER BY parent_id,ordering",
                                 -1, &stmt, NULL);
    if (err == SQLITE_OK) {
        err = sqlite3_step(stmt);
        NSMutableArray *currentChildren = [NSMutableArray array];
        _loadingChildren = YES;
        fixups = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory
                                           valueOptions:NSPointerFunctionsStrongMemory
                                               capacity:0];
        LPGroup *currentParent = nil;
        sqlite3_int64 currentParentID = 0;

        while (err == SQLITE_ROW) {
            sqlite3_int64 rowid = sqlite3_column_int64(stmt, 0);
            sqlite3_int64 parentID = sqlite3_column_int64(stmt, 1);
            sqlite3_int64 ordering = sqlite3_column_int64(stmt, 2);

            if (parentID == 0) {
                if ((unsigned long long)rowid == _launchpadRootID) {
                    _launchpadRootPage = [items objectForKey:@((NSUInteger)rowid)];
                } else if ((unsigned long long)rowid == _launchpadOldVersionRootID) {
                    _launchpadOldVersionsPage = [items objectForKey:@((NSUInteger)rowid)];
                } else {
                    os_log_t log = LPLogSpringboard();
                    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                        os_log_error(log, "Unexpected root level page found. ID = %lld", rowid);
                    }
                }
            } else {
                if (currentParent == nil || currentParentID != parentID) {
                    if (currentParent != nil) {
                        LPApplyLoadedChildren(currentParent, currentChildren);
                    }
                    [currentChildren removeAllObjects];
                    currentParent = [items objectForKey:@(parentID)];
                    currentParentID = parentID;
                }

                id item = [items objectForKey:@(rowid)];
                if (item != nil) {
                    if (currentParent != nil && ordering != (sqlite3_int64)[currentChildren count]) {
                        [fixups setObject:@([currentChildren count]) forKey:@(rowid)];
                        [badContainers addObject:currentParent];
                    }
                    [currentChildren addObject:item];
                }
            }

            err = sqlite3_step(stmt);
        }

        if (err == SQLITE_DONE) {
            if (currentParent != nil) {
                LPApplyLoadedChildren(currentParent, currentChildren);
            }
            if ([badContainers count] != 0) {
                for (id container in badContainers) {
                    os_log_t log = LPLogSpringboard();
                    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
                        os_log_error(log, "%@ has bad children layout. Fixing.", container);
                    }
                }
                [self _fixupOrderingIssues:fixups];
            }
            goto cleanup;
        }
        lineNum = 2532;
    } else {
        lineNum = 2446;
    }

    {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure in %{public}s lineNum=%d err=%d (%{public}s)",
                         "-[LPStorage _loadChildRelationshipsWithItems:]", lineNum, err, sqlite3_errmsg([self database]));
        }
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _loadChildRelationshipsWithItems:]"
                                                               lineNumber:2549
                                                                 database:[self database]
                                                                      ret:err];

cleanup:
    _loadingChildren = NO;
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
}

- (void)_fixupOrderingIssues:(id)mapTable {
    sqlite3_stmt *stmt = NULL;
    int lineNum = 0;
    NSMapEnumerator enumerator = NSEnumerateMapTable(mapTable);

    int err = sqlite3_exec(_db, "BEGIN", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 2568;
        goto log_error;
    }

    err = sqlite3_exec(_db, "\tUPDATE dbinfo SET value=1 WHERE key='ignore_items_update_triggers';\n", NULL, NULL, NULL);
    if (err != SQLITE_OK) {
        lineNum = 2574;
        goto rollback;
    }

    err = sqlite3_prepare_v2([self database], "UPDATE items SET ordering=? WHERE ROWID=?", -1, &stmt, NULL);
    if (err != SQLITE_OK) {
        lineNum = 2577;
        goto rollback;
    }

    {
        void *keyPtr = NULL;
        void *valPtr = NULL;
        while (NSNextMapEnumeratorPair(&enumerator, &keyPtr, &valPtr)) {
            id keyObj = (__bridge id)keyPtr;
            id valObj = (__bridge id)valPtr;
            err = LPBindObject(stmt, 1, keyObj);
            if (err != SQLITE_OK) {
                lineNum = 2587;
                goto rollback;
            }
            err = LPBindObject(stmt, 2, valObj);
            if (err != SQLITE_OK) {
                lineNum = 2590;
                goto rollback;
            }
            err = sqlite3_step(stmt);
            if (err != SQLITE_DONE) {
                lineNum = 2597;
                goto rollback;
            }
            err = sqlite3_reset(stmt);
            if (err != SQLITE_OK) {
                lineNum = 2601;
                goto rollback;
            }
        }
    }

    sqlite3_exec(_db, "\tUPDATE dbinfo SET value=0 WHERE key='ignore_items_update_triggers';\n", NULL, NULL, NULL);
    err = sqlite3_exec(_db, "COMMIT", NULL, NULL, NULL);
    if (err == SQLITE_OK) {
        goto cleanup;
    }
    lineNum = 2607;

rollback:
    sqlite3_exec(_db, "ROLLBACK", NULL, NULL, NULL);

log_error:
    {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure fixing order issues lineNum=%d err=%d (%{public}s)",
                         lineNum, err, sqlite3_errmsg([self database]));
        }
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _fixupOrderingIssues:]"
                                                               lineNumber:2617
                                                                 database:[self database]
                                                                      ret:err];

cleanup:
    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
    NSEndMapTableEnumeration(&enumerator);
}

- (void)_readAllItemObjects {
    NSMapTable *items = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory
                                              valueOptions:NSPointerFunctionsStrongMemory];
    CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();

    [self _loadItemWithQuery:@"SELECT apps.item_id, items.uuid , items.flags, apps.title, apps.storeid, apps.moddate, apps.bookmark, categories.uti, image_cache.size_big, image_cache.image_data, image_cache.size_mini, image_cache.image_data_mini, apps.bundleid FROM apps JOIN items ON apps.rowid=items.rowid JOIN image_cache ON apps.rowid=image_cache.item_id LEFT JOIN categories ON apps.category_id=categories.rowid "
                   withClass:[LPApp class]
                   intoTable:items];
    if (_commitException == nil) {
        [self _loadItemWithQuery:@"SELECT downloading_apps.item_id, items.uuid , items.flags, downloading_apps.title, downloading_apps.bundleid, downloading_apps.storeid, downloading_apps.install_path, categories.uti, image_cache.size_big, image_cache.image_data, image_cache.size_mini, image_cache.image_data_mini FROM downloading_apps JOIN items ON downloading_apps.rowid=items.rowid JOIN image_cache ON downloading_apps.rowid=image_cache.item_id LEFT JOIN categories ON downloading_apps.category_id=categories.rowid "
                       withClass:[LPDownloadingApp class]
                       intoTable:items];
    }
    if (_commitException == nil) {
        NSString *groupQuery = [NSString stringWithFormat:@"SELECT groups.item_id, items.uuid , items.flags, groups.title FROM groups JOIN items ON groups.rowid=items.rowid WHERE items.type=%ld;", (long)2];
        [self _loadItemWithQuery:groupQuery withClass:[LPGroup class] intoTable:items];
    }
    if (_commitException == nil) {
        NSString *pageQuery = [NSString stringWithFormat:@"SELECT groups.item_id, items.uuid, items.flags, groups.title FROM groups JOIN items ON groups.rowid=items.rowid WHERE items.type=%ld;", (long)3];
        [self _loadItemWithQuery:pageQuery withClass:[LPPage class] intoTable:items];
    }
    if (_commitException == nil) {
        NSString *rootQuery = [NSString stringWithFormat:@"SELECT groups.item_id, items.uuid, items.flags, groups.title FROM groups JOIN items ON groups.rowid=items.rowid WHERE items.type=%ld;", (long)1];
        [self _loadItemWithQuery:rootQuery withClass:[LPRoot class] intoTable:items];
    }
    if (_commitException == nil) {
        [self _loadChildRelationshipsWithItems:items];
    }
    if (_commitException == nil) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_DEFAULT)) {
            CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - startTime;
            os_log(log, "LP: It took %f seconds to load all (%lu) items from the data store.",
                   elapsed, (unsigned long)[items count]);
        }
        return;
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s: lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _readAllItemObjects]", 0, 0, sqlite3_errmsg(_db));
    }
    [_commitException raise];
}

- (void)_doDatabaseValidation {
    NSString *reason = nil;
    if (_launchpadRootPage == nil || _launchpadOldVersionsPage == nil) {
        reason = @"Missing root pages";
    } else if (!LPValidateChildrenOfClass(_launchpadRootPage, [LPPage class])) {
        reason = @"Launchpad root has non-pages";
    } else if (!LPValidateChildrenOfClass(_launchpadOldVersionsPage, [LPPage class])) {
        reason = @"LaunchPad versions root has non-pages";
    } else {
        return;
    }
    @throw [NSException exceptionWithName:@"DatabaseValidation" reason:reason userInfo:nil];
}

- (void)clearAllCachedImages {
    if (!_db_queue) return;
    dispatch_async(_db_queue, ^{
        if (self->_db) {
            sqlite3_exec(self->_db,
                         "UPDATE image_cache SET size_big=0, size_mini=0, image_data=NULL, image_data_mini=NULL;",
                         NULL, NULL, NULL);
        }
    });
}

- (void)_updateImageStorageForItem:(id)item {
    id icon = [item iconForStorage];
    id miniIcon = [item miniIconForStorage];
    int bigWidth = (int)CGImageGetWidth((__bridge CGImageRef)icon);
    int miniWidth = (int)CGImageGetWidth((__bridge CGImageRef)miniIcon);
    sqlite3_stmt *stmt = NULL;

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_INFO)) {
        os_log_info(log, "Updating image for %@ (%p,%p)", [item title], (__bridge void *)icon, (__bridge void *)miniIcon);
    }

    int lineNum = 0;
    int err = [_statement_cache statementWithString:(char *)"UPDATE image_cache SET size_big=?, size_mini=?, image_data=?, image_data_mini=? WHERE item_id IN (SELECT rowid FROM items WHERE uuid=?);"
                                           database:_db
                                          statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2722;
        goto error;
    }

    err = sqlite3_bind_int(stmt, 1, bigWidth);
    if (err != SQLITE_OK) {
        lineNum = 2725;
        goto error;
    }

    err = sqlite3_bind_int(stmt, 2, miniWidth);
    if (err != SQLITE_OK) {
        lineNum = 2728;
        goto error;
    }

    {
        NSData *bigData = LPPNGDataForCGImage(icon);
        if ([bigData length] == 0) {
            err = sqlite3_bind_null(stmt, 3);
        } else {
            err = sqlite3_bind_blob(stmt, 3, [bigData bytes], (int)[bigData length], SQLITE_TRANSIENT);
        }
        if (err != SQLITE_OK) {
            lineNum = 2740;
            goto error;
        }

        NSData *miniData = LPPNGDataForCGImage(miniIcon);
        if ([miniData length] == 0) {
            err = sqlite3_bind_null(stmt, 4);
        } else {
            err = sqlite3_bind_blob(stmt, 4, [miniData bytes], (int)[miniData length], SQLITE_TRANSIENT);
        }
        if (err != SQLITE_OK) {
            lineNum = 2752;
            goto error;
        }

        err = LPBindNSString(stmt, 5, [item uuid]);
        if (err != SQLITE_OK) {
            lineNum = 2756;
            goto error;
        }

        err = sqlite3_step(stmt);
        if (err == SQLITE_DONE) {
            return;
        }
        lineNum = 2761;
    }

error:
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s: lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateImageStorageForItem:]", lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateImageStorageForItem:]"
                                                               lineNumber:2766
                                                                 database:[self database]
                                                                      ret:err];
}

- (void)_updateCategoryStorageForItem:(id)item withCategory:(id)category {
    id catID = [self _categoryIDForCategoryUTI:category];
    NSDictionary *values = @{ @"category_id": LPObjectOrNSNull(catID) };
    [self _updateItem:item withColumnValues:values];
}

- (void)_loadImage:(BOOL)big fromApp:(id)app withBlock:(id)block {
    void (^completion)(NSInteger, id) = [block copy];
    sqlite3_stmt *stmt = NULL;
    int col = 0;

    NSString *sql = big
        ? @"select size_big, image_data from image_cache WHERE item_id IN (SELECT rowid FROM items WHERE uuid=?);"
        : @"select size_mini, image_data_mini from image_cache WHERE item_id IN (SELECT rowid FROM items WHERE uuid=?);";

    int lineNum = 0;
    BOOL loaded = NO;
    int err = sqlite3_prepare_v2(_db, [sql UTF8String], -1, &stmt, NULL);
    if (err == SQLITE_OK) {
        NSString *uuid = [app uuid];
        err = sqlite3_bind_text(stmt, 1, [uuid UTF8String], (int)[uuid length], SQLITE_STATIC);
        if (err == SQLITE_OK) {
            err = sqlite3_step(stmt);
            if (err == SQLITE_ROW) {
                LPReadCachedImageFromStatement(stmt, &col, ^(NSInteger size, id image) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(size, image);
                    });
                });
                loaded = YES;
            } else {
                lineNum = 2801;
            }
        } else {
            lineNum = 2795;
        }
    } else {
        lineNum = 2792;
    }

    if (!loaded) {
        os_log_t log = LPLogSpringboard();
        if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
            os_log_error(log, "SQLite failure in %{public}s: lineNum=%d err=%d (%{public}s)",
                         "-[LPStorage _loadImage:fromApp:withBlock:]", lineNum, err, sqlite3_errmsg([self database]));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(0, nil);
        });
    }

    if (stmt != NULL) {
        sqlite3_finalize(stmt);
    }
}

- (BOOL)_updateAppSource:(id)uuid properties:(id)properties inTable:(id)table {
    sqlite3_stmt *stmt = NULL;
    NSMutableString *sql = [NSMutableString string];
    [sql appendFormat:@"UPDATE %@ SET ", table];

    BOOL first = YES;
    for (NSString *key in properties) {
        if (!first) {
            [sql appendString:@", "];
        }
        [sql appendFormat:@"%@=?", key];
        first = NO;
    }
    [sql appendFormat:@" WHERE uuid=?;"];

    int lineNum = 0;
    int err = [_statement_cache statmentWithNSString:sql database:_db statement:&stmt];
    if (err != SQLITE_OK) {
        lineNum = 2857;
        goto error;
    }

    {
        int bindIdx = 1;
        for (NSString *key in properties) {
            err = LPBindObject(stmt, bindIdx, properties[key]);
            if (err != SQLITE_OK) {
                NSLog(@"Failed to bind key=%@ value=%@ during UPDATE of %@", key, properties[key], table);
                lineNum = 2867;
                goto error;
            }
            bindIdx++;
        }

        err = LPBindNSString(stmt, bindIdx, uuid);
        if (err != SQLITE_OK) {
            lineNum = 2874;
            goto error;
        }
    }

    err = sqlite3_step(stmt);
    if (err == SQLITE_DONE) {
        return YES;
    }
    lineNum = 2881;

error:;
    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "SQLite failure in %{public}s for %@ lineNum=%d err=%d (%{public}s)",
                     "-[LPStorage _updateAppSource:properties:inTable:]", self, lineNum, err, sqlite3_errmsg([self database]));
    }
    _commitException = [[LPDatabaseException alloc] initExceptionInMethod:(char *)"-[LPStorage _updateAppSource:properties:inTable:]"
                                                               lineNumber:2885
                                                                 database:[self database]
                                                                      ret:err];
    return NO;
}

- (BOOL)_removeAppSource:(id)uuid fromTable:(id)table {
    sqlite3_stmt *stmt = NULL;
    NSString *sql = [NSString stringWithFormat:@"DELETE FROM %@ WHERE uuid=?", table];
    int err = [_statement_cache statmentWithNSString:sql database:_db statement:&stmt];
    if (err == SQLITE_OK) {
        LPBindNSString(stmt, 1, uuid);
        err = sqlite3_step(stmt);
        if (err == SQLITE_DONE) {
            return YES;
        }
    }

    os_log_t log = LPLogSpringboard();
    if (os_log_type_enabled(log, OS_LOG_TYPE_ERROR)) {
        os_log_error(log, "Failed: DELETE FROM %{public}@ WHERE uuid=%@ %d(%{public}s)",
                     table, uuid, err, sqlite3_errmsg([self database]));
    }
    return NO;
}

- (sqlite3 *)database {
    return _db;
}

- (id)path {
    return _path;
}

- (BOOL)loadingChildren {
    return _loadingChildren;
}

- (BOOL)readOnly {
    return _readOnly;
}

- (id)localization {
    return _localization;
}

- (id)regionCode {
    return _regionCode;
}

- (id)build {
    return _build;
}

- (id)dbInfo {
    return _dbInfo;
}

- (id)commitException {
    return _commitException;
}

@end
