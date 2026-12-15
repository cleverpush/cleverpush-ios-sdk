#import "CPAppBannerModuleInstance.h"
#import "CPAppBannerPassthroughView.h"
#import "CPUtils.h"
#import "CPLog.h"
#import "NSDictionary+SafeExpectations.h"
#import "NSString+VersionComparator.h"
#import "CPSQLiteManager.h"

@interface CPAppBannerModuleInstance()

@end

@implementation CPAppBannerModuleInstance

#pragma mark - Class Variables
NSString *ShownAppBannersDefaultsKey = CLEVERPUSH_SHOWN_APP_BANNERS_KEY;
NSString *currentEventId = @"";
NSMutableDictionary *currentVoucherCodePlaceholder;
NSMutableDictionary *currentEvent;
NSMutableArray *bannersForDeepLink;
NSMutableArray *silentPushAppBannersIds;
NSMutableArray<CPAppBanner*> *banners;
NSMutableArray<CPAppBanner*> *activeBanners;
NSMutableArray<CPAppBanner*> *pendingBanners;
NSMutableArray<CPAppBanner*> *activePendingBanners;
NSMutableArray* pendingBannerListeners;
NSMutableArray<NSDictionary*> *events;
CPAppBannerActionBlock handleBannerOpened;
CPAppBannerShownBlock handleBannerShown;
CPAppBannerClosedBlock handleBannerClosed;
CPSQLiteManager *sqlManager;
CPAppBannerDisplayBlock handleBannerDisplayed;
CPAppBannerPassthroughView *activeBannerOverlay;
CPAppBannerViewController *activeNonBlockingBannerController;

static NSObject *callbackLock;
static NSObject *bannerRequestLock;
BOOL initialized = NO;
BOOL showDrafts = NO;
BOOL pendingBannerRequest = NO;
BOOL bannersDisabled = NO;
BOOL isFromNotification = NO;
BOOL trackingEnabled = YES;
BOOL appBannersNonBlocking = NO;

long MIN_SESSION_LENGTH = 30 * 60;
long MIN_SESSION_LENGTH_DEV = 30;
long lastSessionTimestamp;
long sessions = 0;

NSInteger currentScreenIndex = 0;

int appBannerPerEachSessionValue = 0;
int appBannerPerDayValue = 0;

+ (void)initialize {
    if (self == [CPAppBannerModuleInstance class]) {
        callbackLock = [[NSObject alloc] init];
        bannerRequestLock = [[NSObject alloc] init];
    }
}

#pragma mark - Get sessions from NSUserDefaults
- (long)getSessions {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    return [userDefaults integerForKey:CLEVERPUSH_APP_BANNER_SESSIONS_KEY];
}

#pragma mark - Save sessions in NSUserDefaults
- (void)saveSessions {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    [userDefaults setInteger:sessions forKey:CLEVERPUSH_APP_BANNER_SESSIONS_KEY];
    [userDefaults synchronize];
}

#pragma mark - Call back while banner has been open-up successfully
- (void)setBannerOpenedCallback:(CPAppBannerActionBlock)callback {
    @synchronized(callbackLock) {
        handleBannerOpened = callback;
    }
}

#pragma mark - Call back while banner has been open-up successfully
- (void)setBannerShownCallback:(CPAppBannerShownBlock)callback {
    @synchronized(callbackLock) {
        handleBannerShown = callback;
    }
}

#pragma mark - Callback while banner has been successfully ready to display
- (void)setShowAppBannerCallback:(CPAppBannerDisplayBlock)callback {
    @synchronized(callbackLock) {
        handleBannerDisplayed = callback;
    }
}

#pragma mark - load the events
- (void)triggerEvent:(NSString *)eventId properties:(NSDictionary *)properties {
    if ([self getEvents] != nil) {
        NSDictionary *event = @{
            @"id": eventId,
            @"properties": properties ?: [NSDictionary new]
        };
        [events addObject:event];
        currentEvent = [event mutableCopy];
    } else {
        [CPLog debug:@"triggerEvent - events are nil"];
    }
    [self startup];
}

#pragma mark - Show banners by channel-id and banner-id
- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId {
    [self showBanner:channelId bannerId:bannerId notificationId:nil force:NO appBannerClosedCallback:nil];
}

- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId appBannerClosedCallback:(CPAppBannerClosedBlock)appBannerClosedCallback {
    [self showBanner:channelId bannerId:bannerId notificationId:nil force:NO appBannerClosedCallback:appBannerClosedCallback];
}

- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId force:(BOOL)force{
    [self showBanner:channelId bannerId:bannerId notificationId:nil force:force appBannerClosedCallback:nil];
}

- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId force:(BOOL)force appBannerClosedCallback:(CPAppBannerClosedBlock)appBannerClosedCallback{
    [self showBanner:channelId bannerId:bannerId notificationId:nil force:force appBannerClosedCallback:appBannerClosedCallback];
}

#pragma mark - Show banners by channel-id and banner-id
- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId notificationId:(NSString*)notificationId force:(BOOL)force {
    [self showBanner:channelId bannerId:bannerId notificationId:notificationId force:force appBannerClosedCallback:nil];
}

- (void)showBanner:(NSString*)channelId bannerId:(NSString*)bannerId notificationId:(NSString*)notificationId force:(BOOL)force appBannerClosedCallback:(CPAppBannerClosedBlock)appBannerClosedCallback {
    [self getBanners:channelId bannerId:bannerId notificationId:notificationId groupId:nil completion:^(NSMutableArray<CPAppBanner *> *banners) {
        NSMutableArray<CPAppBanner *> *bannersCopy = [banners mutableCopy];
        for (CPAppBanner* banner in bannersCopy) {
            if ([banner.id isEqualToString:bannerId]) {
                if ([self getBannersDisabled]) {
                    [pendingBanners addObject:banner];
                    break;
                }
                if (![CPUtils isNullOrEmpty:notificationId]) {
                    if (!force && banner.triggers.count > 0) {
                        [self validatePushBannerTrigger:banner force:force notificationId:notificationId];
                    } else {
                        [self showBanner:banner force:force notificationId:notificationId];
                    }
                } else {
                    [self showBanner:banner force:force];
                }
                if (appBannerClosedCallback != nil) {
                    @synchronized(callbackLock) {
                        handleBannerClosed = appBannerClosedCallback;
                    }
                }
                
                break;
            }
        }
    }];
}

#pragma mark - Initialised and load the data in to banner by creating banner and schedule banners
- (void)startup {
    activeBanners = [[NSMutableArray alloc] init];
    [self createBanners:banners];
    [self scheduleBanners];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(getCurrentAppBannerPageIndex:)
                                                         name:@"getCurrentAppBannerPageIndexValue"
                                                       object:nil];
}

- (BOOL)bannerHasDeepLinkCondition:(CPAppBanner *)banner {
    if (banner.triggerType != CPAppBannerTriggerTypeConditions) {
        return NO;
    }
    for (CPAppBannerTrigger *trigger in banner.triggers) {
        for (CPAppBannerTriggerCondition *condition in trigger.conditions) {
            if (condition.type == CPAppBannerTriggerConditionTypeDeepLink) {
                return YES;
            }
        }
    }
    return NO;
}

- (void)evaluateDeepLinkBanners {
    @synchronized (bannerRequestLock) {
        NSMutableArray *previousIds = [NSMutableArray array];
        for (CPAppBanner *banner in [self getActiveBanners]) {
            if (![CPUtils isNullOrEmpty:banner.id]) {
                [previousIds addObject:banner.id];
            }
        }

        [self createBanners:banners];

        NSMutableArray<CPAppBanner*> *activeCopy = [[self getActiveBanners] mutableCopy];
        for (CPAppBanner *banner in activeCopy) {
            if ([previousIds containsObject:banner.id]) {
                if (banner.frequency != CPAppBannerFrequencyEveryTrigger || ![self isBannerShown:banner.id]) {
                    continue;
                }
            }
            if (![self bannerHasDeepLinkCondition:banner]) {
                continue;
            }
            if ([self getBannersDisabled]) {
                if (pendingBanners == nil) {
                    pendingBanners = [[NSMutableArray alloc] init];
                }
                BOOL alreadyPending = NO;
                for (CPAppBanner *pendingBanner in pendingBanners) {
                    if ([pendingBanner.id isEqualToString:banner.id]) {
                        alreadyPending = YES;
                        break;
                    }
                }
                if (!alreadyPending) {
                    [pendingBanners addObject:banner];
                }
                [activeBanners removeObject:banner];
                continue;
            }
            NSTimeInterval delay = [self calculateDelayForBanner:banner];
            [self scheduleBannerDisplay:banner withDelaySeconds:delay];
        }
    }
}

#pragma mark - Release memories of currentAppBanner
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - fetch the details of shownAppBanners from NSUserDefaults by key CleverPush_SHOWN_APP_BANNERS
- (NSMutableArray*)shownAppBanners {
    NSMutableArray* shownAppBanners = [NSMutableArray arrayWithArray:[[NSUserDefaults standardUserDefaults] objectForKey:ShownAppBannersDefaultsKey]];
    if (!shownAppBanners) {
        shownAppBanners = [[NSMutableArray alloc] init];
    }
    return shownAppBanners;
}

#pragma mark - function determine that the banner is visible or not
- (BOOL)isBannerShown:(NSString*)bannerId {
    return [[self shownAppBanners] containsObject:bannerId];
}

#pragma mark - update/set the NSUserDefaults of key CleverPush_SHOWN_APP_BANNERS
- (void)setBannerIsShown:(CPAppBanner*)banner {
    NSMutableArray* shownAppBanners = [self shownAppBanners];
    if (banner.id != nil && ![banner.id isKindOfClass:[NSNull class]] && [banner.id isKindOfClass:[NSString class]]) {
        [shownAppBanners addObject:banner.id];
    }

    if (banner.connectedBanners != nil) {
        for (NSString *connectedBannerId in banner.connectedBanners) {
            if ([shownAppBanners containsObject:connectedBannerId]) {
                continue;
            }
            if (connectedBannerId != nil && ![connectedBannerId isKindOfClass:[NSNull class]] && [connectedBannerId isKindOfClass:[NSString class]]) {
                [shownAppBanners addObject:connectedBannerId];
            }
        }
    }

    [[NSUserDefaults standardUserDefaults] setObject:shownAppBanners forKey:ShownAppBannersDefaultsKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

#pragma mark - Safely read the stored first display records (always returns a valid array)
- (NSArray*)getStoredBannerFirstDisplayRecords {
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:CLEVERPUSH_BANNER_FIRST_DISPLAY_DATE_KEY];
    if (![stored isKindOfClass:[NSArray class]]) {
        return @[];
    }
    return (NSArray*)stored;
}

#pragma mark - Store the first display date for a banner (used for relative_to_delivery expiry)
- (void)setBannerFirstDisplayDate:(CPAppBanner*)banner {
    if (banner == nil || ![banner isKindOfClass:[CPAppBanner class]]) {
        return;
    }

    NSString *bannerId = banner.id;
    if (![bannerId isKindOfClass:[NSString class]] || [CPUtils isNullOrEmpty:bannerId]) {
        return;
    }

    NSMutableArray *firstDisplayRecords = [[self getStoredBannerFirstDisplayRecords] mutableCopy];

    for (id record in firstDisplayRecords) {
        if (![record isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        id existingId = record[@"id"];
        if ([existingId isKindOfClass:[NSString class]] && [existingId isEqualToString:bannerId]) {
            return;
        }
    }

    NSMutableDictionary *newRecord = [NSMutableDictionary dictionary];
    newRecord[@"id"] = bannerId;
    newRecord[@"date"] = [NSDate date];
    [firstDisplayRecords addObject:newRecord];

    [[NSUserDefaults standardUserDefaults] setObject:firstDisplayRecords forKey:CLEVERPUSH_BANNER_FIRST_DISPLAY_DATE_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

#pragma mark - Retrieve the first display date for a banner
- (NSDate*)getBannerFirstDisplayDate:(NSString*)bannerId {
    if (![bannerId isKindOfClass:[NSString class]] || [CPUtils isNullOrEmpty:bannerId]) {
        return nil;
    }

    for (id record in [self getStoredBannerFirstDisplayRecords]) {
        if (![record isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        id existingId = record[@"id"];
        if ([existingId isKindOfClass:[NSString class]] && [existingId isEqualToString:bannerId]) {
            id date = record[@"date"];
            if ([date isKindOfClass:[NSDate class]]) {
                return (NSDate*)date;
            }
            return nil;
        }
    }
    return nil;
}

#pragma mark - Clear the stored first display date for a specific banner
- (void)clearBannerDeliveryDate:(NSString*)bannerId {
    if (![bannerId isKindOfClass:[NSString class]] || [CPUtils isNullOrEmpty:bannerId]) {
        return;
    }

    NSArray *firstDisplayRecords = [self getStoredBannerFirstDisplayRecords];
    if (firstDisplayRecords.count == 0) {
        return;
    }

    NSMutableArray *updatedRecords = [NSMutableArray array];
    for (id record in firstDisplayRecords) {
        if (![record isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        id existingId = record[@"id"];
        if ([existingId isKindOfClass:[NSString class]] && [existingId isEqualToString:bannerId]) {
            continue;
        }
        [updatedRecords addObject:record];
    }

    [[NSUserDefaults standardUserDefaults] setObject:updatedRecords forKey:CLEVERPUSH_BANNER_FIRST_DISPLAY_DATE_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

#pragma mark - Clear the stored first display dates for all banners
- (void)clearAllBannerDeliveryDates {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:CLEVERPUSH_BANNER_FIRST_DISPLAY_DATE_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

#pragma mark - Initialised a session
- (void)initSession:(NSString*)channelId afterInit:(BOOL)afterInit {
	[self showPendingSilentPushAppBannersIds:channelId];

    if ([self getLastSessionTimestamp] > 0
        && ((long)NSDate.date.timeIntervalSince1970 - [self getLastSessionTimestamp]) < [self getMinimumSessionLength]
        ) {
        return;
    }
    activeBanners = [self getActiveBanners];
    [self setLastSessionTimestamp:(long)NSDate.date.timeIntervalSince1970];
    [self setSessions:sessions + 1];
    [self saveSessions];

    if (afterInit) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(void) {
            [self getBanners:channelId completion:^(NSMutableArray<CPAppBanner*>* banners) {
                [self startup];
            }];
        });
    }
}

#pragma mark - Initialised a banner with channel
- (void)initBannersWithChannel:(NSString*)channelId showDrafts:(BOOL)showDraftsParam fromNotification:(BOOL)fromNotification {
    @synchronized(bannerRequestLock) {
        if ([self isInitialized]) {
            return;
        }

        [self setPendingBannerListeners:[NSMutableArray new]];
        [self setActiveBanners:[NSMutableArray new]];
        [self setPendingBanners:[NSMutableArray new]];
        activePendingBanners = [NSMutableArray new];
        [self setEvents:[NSMutableArray new]];
        [self updateInitialisedFlag:YES];
        [self setFromNotification:fromNotification];
        [self setPendingBannerRequest:NO];
    }

    [[NSUserDefaults standardUserDefaults] setBool:false forKey:CLEVERPUSH_APP_BANNER_VISIBLE_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];

    [self loadBannersDisabled];
    [self updateShowDraftsFlag:showDraftsParam];
    [self setSessions:[self getSessions]];
    [self resetSessionBannerCount];
    if (![self isFromNotification]) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(void) {
            [self getBanners:channelId completion:^(NSMutableArray<CPAppBanner*>* banners) {
                [self startup];
            }];
        });
    }
}

#pragma mark - Get the banner details by api call and load the banner data in to class variables
- (void)getBanners:(NSString*)channelId completion:(void(^)(NSMutableArray<CPAppBanner*>*))callback {
    [self getBanners:channelId bannerId:nil notificationId:nil groupId:nil completion:callback];
}

#pragma mark - Get the banner details by api call and load the banner data in to class variables
- (void)getBanners:(NSString*)channelId bannerId:(NSString*)bannerId notificationId:(NSString*)notificationId groupId:(NSString*)groupId completion:(void(^)(NSMutableArray<CPAppBanner*>*))callback {
    if ([CPUtils isNullOrEmpty:channelId]) {
        [CPLog error:@"CleverPush: getBanners: channelId is nil or empty, skipping API call"];
        return;
    }

    if (notificationId == nil) {
        BOOL shouldReturn = NO;
        @synchronized(bannerRequestLock) {
            if (pendingBannerListeners == nil) {
                pendingBannerListeners = [NSMutableArray new];
            }
            if (callback != nil) {
                [pendingBannerListeners addObject:[callback copy]];
            }
            if (pendingBannerRequest) {
                shouldReturn = YES;
            } else {
                pendingBannerRequest = YES;
            }
        }
        if (shouldReturn) {
            return;
        }
    }

    NSString* bannersPath = [NSString stringWithFormat:@"channel/%@/app-banners?platformName=iOS", channelId];

    if ([CleverPush isDevelopmentModeEnabled]) {
        bannersPath = [NSString stringWithFormat:@"%@&t=%f", bannersPath, NSDate.date.timeIntervalSince1970];
    }

    if (notificationId != nil) {
        bannersPath = [NSString stringWithFormat:@"%@&notificationId=%@", bannersPath, notificationId];
    }

    CleverPushHTTPClient *httpClient = [CleverPushHTTPClient sharedClient];
    if (httpClient == nil) {
        [CPLog error:@"Failed getting app banners because HTTP client is nil"];
        @synchronized(bannerRequestLock) {
            pendingBannerRequest = NO;
            pendingBannerListeners = [NSMutableArray new];
        }
        return;
    }

    NSMutableURLRequest* request = [httpClient requestWithMethod:HTTP_GET path:bannersPath];
    if (request == nil) {
        [CPLog error:@"Failed getting app banners because request creation failed"];
        @synchronized(bannerRequestLock) {
            pendingBannerRequest = NO;
            pendingBannerListeners = [NSMutableArray new];
        }
        return;
    }

    [CleverPush enqueueRequest:request onSuccess:^(NSDictionary* result) {
        NSMutableArray *jsonBanners = [[NSMutableArray alloc] init];
        BOOL useGroupId = groupId != nil && ![groupId isEqualToString:@""];

        if (useGroupId) {
            NSPredicate *predicate = [NSCompoundPredicate andPredicateWithSubpredicates:@[[NSPredicate predicateWithFormat:[NSString stringWithFormat:@"SELF contains '%@'", groupId]], [NSPredicate predicateWithFormat:[NSString stringWithFormat:@"SELF contains 'published'"]]]];
            jsonBanners = [[[result objectForKey:@"banners"] filteredArrayUsingPredicate:predicate] mutableCopy];
        } else {
            jsonBanners = [[result objectForKey:@"banners"] mutableCopy];
        }
        
        if (jsonBanners != nil) {
            NSArray *sortedArray = [self sortArrayByDateAndAlphabet:jsonBanners];
            jsonBanners = [sortedArray mutableCopy];
            [self setBanners:[NSMutableArray new]];
            for (NSDictionary* json in jsonBanners) {
                CPAppBanner* banner = [[CPAppBanner alloc] initWithJson:json];

                if (useGroupId) {
                    if (![self bannerTargetingAllowed:banner]) {
                        continue;
                    }
                    if (![self bannerTargetingWithEventFiltersAllowed:banner]) {
                        continue;
                    }

                    if (![self bannerTimeAllowed:banner]) {
                        continue;
                    }
                }

                [banners addObject:banner];
            }

            if (notificationId && callback) {
                callback([self getListOfBanners]);
            } else {
                NSArray *listeners = nil;
                @synchronized(bannerRequestLock) {
                    listeners = [pendingBannerListeners copy];
                    pendingBannerRequest = NO;
                    pendingBannerListeners = [NSMutableArray new];
                }
                for (void (^listener)(NSMutableArray<CPAppBanner*>*) in listeners) {
                    if (listener && [self getListOfBanners]) {
                        __strong void (^callbackBlock)(NSMutableArray<CPAppBanner*>*) = listener;
                        callbackBlock([self getListOfBanners]);
                    }
                }
            }
            if (notificationId != nil) {
                @synchronized(bannerRequestLock) {
                    pendingBannerRequest = NO;
                    pendingBannerListeners = [NSMutableArray new];
                }
            }
        }
    } onFailure:^(NSError* error) {
        @synchronized(bannerRequestLock) {
            pendingBannerRequest = NO;
            pendingBannerListeners = [NSMutableArray new];
        }
        [CPLog error:@"Failed getting app banners %@", error];
    }];
}

#pragma mark - check the banner targeting with the events filter allowed or not.
- (NSArray<CPAppBannerEventFilters *> *)compareTargetEvents:(NSArray<CPAppBannerEventFilters *> *)targetEvents
                                          withDatabaseArray:(NSArray<CPAppBannerEventFilters *> *)targetEventsFromDatabase {
    NSMutableArray<CPAppBannerEventFilters *> *filteredResults = [NSMutableArray array];

    for (CPAppBannerEventFilters *eventsObject in targetEvents) {
        if (eventsObject.eventProperties.count > 0) {
            for (CPAppBannerTriggerConditionEventProperty *eventsObjectData in eventsObject.eventProperties) {
                for (CPAppBannerEventFilters *eventsObjectFromDatabase in targetEventsFromDatabase) {
                    if ([eventsObject.event isEqualToString:eventsObjectFromDatabase.event] &&
                        [eventsObject.property isEqualToString:eventsObjectFromDatabase.property] &&
                        [eventsObject.relation isEqualToString:eventsObjectFromDatabase.relation] &&
                        [eventsObject.value isEqualToString:eventsObjectFromDatabase.value] &&
                        [eventsObject.fromValue isEqualToString:eventsObjectFromDatabase.fromValue] &&
                        [eventsObject.toValue isEqualToString:eventsObjectFromDatabase.toValue] &&
                        [eventsObjectFromDatabase.eventValue isEqualToString:eventsObjectData.value] &&
                        [eventsObjectFromDatabase.eventProperty isEqualToString:eventsObjectData.property] &&
                        [eventsObjectFromDatabase.eventRelation isEqualToString:eventsObjectData.relation] ) {
                        [filteredResults addObject:eventsObjectFromDatabase];
                        break;
                    }
                }
            }
        } else {
            for (CPAppBannerEventFilters *eventsObjectFromDatabase in targetEventsFromDatabase) {
                if ([eventsObject.event isEqualToString:eventsObjectFromDatabase.event] &&
                    [eventsObject.property isEqualToString:eventsObjectFromDatabase.property] &&
                    [eventsObject.relation isEqualToString:eventsObjectFromDatabase.relation] &&
                    [eventsObject.value isEqualToString:eventsObjectFromDatabase.value] &&
                    [eventsObject.fromValue isEqualToString:eventsObjectFromDatabase.fromValue] &&
                    [eventsObject.toValue isEqualToString:eventsObjectFromDatabase.toValue] &&
                    [eventsObjectFromDatabase.eventValue isEqualToString:@""] &&
                    [eventsObjectFromDatabase.eventProperty isEqualToString:@""] &&
                    [eventsObjectFromDatabase.eventRelation isEqualToString:@""] ) {
                    [filteredResults addObject:eventsObjectFromDatabase];
                    break;
                }
            }
        }
    }
    return filteredResults;
}

#pragma mark - check the banner triggering allowed as per selected event filters.
- (BOOL)checkEventFilter:(NSString*)value compareWith:(NSString*)compareValue relation:(NSString*)relation isAllowed:(BOOL)allowed compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo property:(NSString*)property createdAt:(NSString*)createdAt {
    return [self checkEventFilter:value compareWith:compareValue compareWithFrom:compareValueFrom compareWithTo:compareValueTo relation:relation isAllowed:allowed property:property createdAt:createdAt];
}

#pragma mark - check the banner triggering allowed as per selected event filters.
- (BOOL)bannerTargetingWithEventFiltersAllowed:(CPAppBanner*)banner {
    __block BOOL allowed = YES;
    CPSQLiteManager *sqlManager = [CPSQLiteManager sharedManager];

    if (banner.eventFilters.count > 0) {
        NSString *currentTimeStamp = [CPUtils getCurrentTimestampWithFormat:@"yyyy-MM-dd HH:mm:ss"];

        for (CPAppBannerEventFilters *events in banner.eventFilters) {
            if (![self isValidTargetValuesWithEvent:events.event property:events.property relation:events.relation value:events.value fromValue:events.fromValue toValue:events.toValue bannerId:banner.id]) {
                continue;
            }

            if (events.eventProperties.count > 0) {
                for (CPAppBannerTriggerConditionEventProperty *eventProperties in events.eventProperties) {
                    [sqlManager insert:banner.id eventId:events.event property:events.property value:events.value relation:events.relation count:@0 createdDateTime:currentTimeStamp updatedDateTime:currentTimeStamp fromValue:events.fromValue toValue:events.toValue eventProperty:eventProperties.property eventValue:eventProperties.value eventRelation:eventProperties.relation];
                }
            } else {
                [sqlManager insert:banner.id eventId:events.event property:events.property value:events.value relation:events.relation count:@0 createdDateTime:currentTimeStamp updatedDateTime:currentTimeStamp fromValue:events.fromValue toValue:events.toValue eventProperty:@"" eventValue:@"" eventRelation:@""];
            }
        }

        NSMutableArray<NSDictionary *> *eventsCopy = [[NSMutableArray alloc]init];
        eventsCopy = [events mutableCopy];
        if (eventsCopy.count == 0) {
            allowed = NO;
            return allowed;
        }


        NSMutableArray<CPAppBannerEventFilters *> *eventFilteredRecords = [[NSMutableArray alloc] init];
        for (CPAppBannerEventFilters *eventsObj in banner.eventFilters) {
            if (eventsObj.eventProperties.count > 0) {
                for (CPAppBannerTriggerConditionEventProperty *eventProperties in eventsObj.eventProperties) {
                    NSArray<CPAppBannerEventFilters *> *filteredRecords = [sqlManager getRecordsForEvent:banner.id eventId:eventsObj.event property:eventsObj.property value:eventsObj.value relation:eventsObj.relation fromValue:eventsObj.fromValue toValue:eventsObj.toValue eventProperty:eventProperties.property eventValue:eventProperties.value eventRelation:eventProperties.relation];
                    [eventFilteredRecords addObjectsFromArray:filteredRecords];
                }
            } else {
                NSArray<CPAppBannerEventFilters *> *filteredRecords = [sqlManager getRecordsForEvent:banner.id eventId:eventsObj.event property:eventsObj.property value:eventsObj.value relation:eventsObj.relation fromValue:eventsObj.fromValue toValue:eventsObj.toValue eventProperty:@"" eventValue:@"" eventRelation:@""];
                [eventFilteredRecords addObjectsFromArray:filteredRecords];
            }
        }

        if (eventFilteredRecords.count == 0) {
            allowed = NO;
            return allowed;
        }

        for (CPAppBannerEventFilters *eventsObj in banner.eventFilters) {
            if (eventsObj.eventProperties.count > 0) {
                BOOL allPropertiesMatch = YES;
                for (CPAppBannerTriggerConditionEventProperty *propertyDict in eventsObj.eventProperties) {
                    NSString *property = propertyDict.property;
                    NSString *value = propertyDict.value;
                    BOOL propertyMatched = NO;

                    for (NSDictionary *eventDict in eventsCopy) {
                        NSString *eventId = eventDict[@"id"];
                        NSDictionary *properties = eventDict[@"properties"];
                        if ([eventId isEqualToString:eventsObj.event]) {
                            if ([properties[property] isEqualToString:value]) {
                                propertyMatched = YES;
                                break;
                            }
                        }
                    }

                    if (!propertyMatched) {
                        allPropertiesMatch = NO;
                        allowed = NO;
                        return allowed;
                    }
                }

                if (allPropertiesMatch) {
                    for (CPAppBannerEventFilters *event in eventFilteredRecords) {
                        allowed = [self checkEventFilter:event.value compareWith:event.count compareWithFrom:event.fromValue compareWithTo:event.toValue relation:event.relation isAllowed:YES property:event.property createdAt:event.createdAt];
                        if (!allowed) {
                            return NO;
                        }
                    }
                }
            } else {
                for (CPAppBannerEventFilters *event in eventFilteredRecords) {
                    allowed = [self checkEventFilter:event.value compareWith:event.count compareWithFrom:event.fromValue compareWithTo:event.toValue relation:event.relation isAllowed:YES property:event.property createdAt:event.createdAt];
                    if (!allowed) {
                        return NO;
                    }
                }
            }
        }
    }

    return allowed;
}

- (BOOL)checkEventFilter:(NSString*)value compareWith:(NSString*)compareValue compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo relation:(NSString*)relation isAllowed:(BOOL)allowed property:(NSString*)property createdAt:(NSString*)createdAt {
    if (relation == nil || compareValue == nil) {
        allowed = NO;
    }

    NSDate *currentDate = [NSDate date];
    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    [dateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    NSDate *createdDate = [dateFormatter dateFromString:createdAt];

    if (createdDate != nil) {
        NSCalendar *calendar = [NSCalendar currentCalendar];
        NSCalendarUnit units = NSCalendarUnitDay;
        NSDateComponents *components = [calendar components:units
                                                   fromDate:currentDate
                                                     toDate:createdDate
                                                    options:0];
        NSInteger daysDifference = [components day];

        if (allowed && daysDifference > [property intValue]) {
            allowed = NO;
        }
    }

    if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeEquals)]) {
        if (![value isEqualToVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeGreaterThan)]) {
        if (![value isEqualOrOlderThanVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeLessThan)]) {
        if (![value isEqualOrNewerThanVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeBetween)]) {
        if (![value isBetweenVersion:compareValueFrom andVersion:compareValueTo]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeNotEqual)]) {
        if (![value isEqualToVersion:compareValue]) {
            allowed = NO;
        }
    }
    return allowed;
}

- (BOOL)isValidTargetValuesWithEvent:(NSString *)event property:(NSString *)property relation:(NSString *)relation value:(NSString *)value fromValue:(NSString *)fromValue toValue:(NSString *)toValue bannerId:(NSString *)bannerId {
    if (event == nil || [event isEqualToString:@""]) {
        [CPLog debug:@"Skipping Target in banner %@ because: track event is not valid", bannerId];
        return NO;
    }
    if (![self isValidIntegerValue:property]) {
        [CPLog debug:@"Skipping Target in banner %@ because: property value is not valid", bannerId];
        return NO;
    }
    if (relation == nil || [relation isEqualToString:@""]) {
        [CPLog debug:@"Skipping Target in banner %@ because: relation is not valid", bannerId];
        return NO;
    }
    if ([relation isEqualToString:@"between"]) {
        if (![self isValidIntegerValue:fromValue]) {
            [CPLog debug:@"Skipping Target in banner %@ because: from value is not valid", bannerId];
            return NO;
        }
        if (![self isValidIntegerValue:toValue]) {
            [CPLog debug:@"Skipping Target in banner %@ because: to value is not valid", bannerId];
            return NO;
        }
    } else {
        if (![self isValidIntegerValue:value]) {
            [CPLog debug:@"Skipping Target in banner %@ because: value is not valid", bannerId];
            return NO;
        }
    }
    return YES;
}

- (BOOL)isValidIntegerValue:(NSString *)value {
    if (value == nil || [value isEqualToString:@""] || [value doubleValue] < 0 || [value doubleValue] != (int)[value doubleValue]) {
        return NO;
    }
    return YES;
}

#pragma mark - check the banner triggering allowed or not.
- (BOOL)bannerTargetingAllowed:(CPAppBanner*)banner {
    BOOL allowed = YES;

    if (banner.languages.count > 0) {
        NSString *currentLanguage = [[NSUserDefaults standardUserDefaults] stringForKey:CLEVERPUSH_SUBSCRIPTION_LANGUAGE_KEY];
        if ([CleverPush isSubscribed] && ![CPUtils isNullOrEmpty:currentLanguage]) {
            if (![banner.languages containsObject:currentLanguage]) {
                allowed = NO;
            }
        } else if ([NSLocale preferredLanguages].count > 0) {
            NSString *preferredLanguage = [NSLocale preferredLanguages].firstObject;
            preferredLanguage = [[preferredLanguage componentsSeparatedByString:@"-"] firstObject];
            if (![banner.languages containsObject:preferredLanguage]) {
                allowed = NO;
            }
        }
    }
    
    if (banner.subscribedType == CPAppBannerSubscribedTypeSubscribed && ![CleverPush isSubscribed]) {
        allowed = NO;
    }

    if (banner.subscribedType == CPAppBannerSubscribedTypeUnsubscribed && [CleverPush isSubscribed]) {
        allowed = NO;
    }

    if (![self isNotificationPermissionAllowedForBanner:banner]) {
        allowed = NO;
    }

    if (allowed && banner.tags && [banner.tags count] > 0) {
        allowed = NO;
        for (NSString *tag in banner.tags) {
            if ([CleverPush hasSubscriptionTag:tag]) {
                allowed = YES;
                break;
            }
        }
    }

    if (allowed && banner.excludeTags && [banner.excludeTags count] > 0) {
        for (NSString *tag in banner.excludeTags) {
            if ([CleverPush hasSubscriptionTag:tag]) {
                allowed = NO;
                break;
            }
        }
    }

    if (allowed && banner.topics && [banner.topics count] > 0) {
        allowed = NO;
        for (NSString *topic in banner.topics) {
            if ([CleverPush hasSubscriptionTopic:topic]) {
                allowed = YES;
                break;
            }
        }
    }

    if (allowed && banner.excludeTopics && [banner.excludeTopics count] > 0) {
        for (NSString *topic in banner.excludeTopics) {
            if ([CleverPush hasSubscriptionTopic:topic]) {
                allowed = NO;
                break;
            }
        }
    }

    if (allowed && banner.attributes && [banner.attributes count] > 0) {
        if (![CleverPush isSubscribed]) {
            return NO;
        }
        
        BOOL isAttributesLogicOr = (banner.attributesLogic == CPAppBannerAttributeLogicTypeOr);
        
        for (NSDictionary *attribute in banner.attributes) {
            NSString *attributeId = [attribute cleverPushStringForKey:@"id"];
            NSString *compareAttributeValue = [attribute cleverPushStringForKey:@"value"];
            NSString *fromValue = [attribute cleverPushStringForKey:@"fromValue"];
            NSString *toValue = [attribute cleverPushStringForKey:@"toValue"];
            id attributeValueObj = [CleverPush getSubscriptionAttribute:attributeId];
            NSString *relation = [attribute cleverPushStringForKey:@"relation"];
            BOOL currentMatch = NO;
            
            if ([CPUtils isNullOrEmpty:compareAttributeValue]) {
                compareAttributeValue = @"";
            }

            if ([CPUtils isNullOrEmpty:fromValue]) {
                fromValue = @"";
            }

            if ([CPUtils isNullOrEmpty:toValue]) {
                toValue = @"";
            }

            if ([CPUtils isNullOrEmpty:relation]) {
                relation = @"equals";
            }
            
            if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeExists)]) {
                NSDictionary *subscriptionAttributes = [CleverPush getSubscriptionAttributes];
                BOOL keyExists = NO;
                if (subscriptionAttributes != nil && attributeId != nil) {
                    keyExists = [subscriptionAttributes objectForKey:attributeId] != nil;
                }
                currentMatch = keyExists;
            } else if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeNotExists)]) {
                NSDictionary *subscriptionAttributes = [CleverPush getSubscriptionAttributes];
                BOOL keyExists = NO;
                if (subscriptionAttributes != nil && attributeId != nil) {
                    keyExists = [subscriptionAttributes objectForKey:attributeId] != nil;
                }
                currentMatch = !keyExists;
            } else if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeIsEmpty)]) {
                NSDictionary *subscriptionAttributes = [CleverPush getSubscriptionAttributes];
                id storedValue = nil;
                BOOL keyExists = NO;
                if (subscriptionAttributes != nil && attributeId != nil) {
                    storedValue = [subscriptionAttributes objectForKey:attributeId];
                    keyExists = storedValue != nil;
                }
                currentMatch = keyExists && [self isSubscriptionAttributeValueEmpty:storedValue];
            } else if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeContainsSubstring)]) {
                if ([attributeValueObj isKindOfClass:[NSString class]]) {
                    NSString *attributeValue = (NSString *)attributeValueObj;
                    currentMatch = [attributeValue containsString:compareAttributeValue];
                } else if ([attributeValueObj isKindOfClass:[NSArray class]]) {
                    NSArray *availableValues = (NSArray *)attributeValueObj;
                    for (NSString *arrayItem in availableValues) {
                        if (arrayItem && [arrayItem containsString:compareAttributeValue]) {
                            currentMatch = YES;
                            break;
                        }
                    }
                }
            } else {
                NSString *attributeValue = nil;
                if ([attributeValueObj isKindOfClass:[NSString class]]) {
                    attributeValue = (NSString *)attributeValueObj;
                } else if ([attributeValueObj isKindOfClass:[NSArray class]]) {
                    NSArray *availableValues = (NSArray *)attributeValueObj;
                    for (NSString *arrayItem in availableValues) {
                        if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeContains)]) {
                            if (arrayItem && [arrayItem containsString:compareAttributeValue]) {
                                attributeValue = arrayItem;
                                break;
                            }
                        } else if ([arrayItem isEqualToString:compareAttributeValue]) {
                            attributeValue = arrayItem;
                            break;
                        }
                    }
                }
                
                if (attributeValue == nil) {
                    if ([relation isEqualToString:filterRelationType(CPFilterRelationTypeNotContains)] || isAttributesLogicOr) {
                        attributeValue = @"";
                    } else {
                        return NO;
                    }
                }
                
                currentMatch = [self checkRelationFilter:attributeValue compareWith:compareAttributeValue relation:relation isAllowed:YES compareWithFrom:fromValue compareWithTo:toValue];
            }
            
            if (isAttributesLogicOr && currentMatch) {
                return YES;
            }
            
            if (!isAttributesLogicOr && !currentMatch) {
                return NO;
            }
        }
        
        return !isAttributesLogicOr;
    }

    NSString* appVersion = [[NSBundle mainBundle].infoDictionary valueForKey:@"CFBundleShortVersionString"];
    if (allowed) {
        allowed = [self checkRelationAppVersionFilter:appVersion compareWith:banner.appVersionFilterValue relation:banner.appVersionFilterRelation isAllowed:TRUE compareWithFrom:banner.fromVersion compareWithTo:banner.toVersion];
    }
    
    if (allowed && banner.osTarget && [banner.osTarget count] > 0) {
        NSString* deviceOSVersion = [[UIDevice currentDevice] systemVersion];
        BOOL osVersionAllowed = NO;
        BOOL hasMatchingPlatform = NO;

        for (NSDictionary *osTarget in banner.osTarget) {
            NSString *platform = [osTarget cleverPushStringForKey:@"platform"];
            NSString *operator = [osTarget cleverPushStringForKey:@"operator"];
            NSString *target = [osTarget cleverPushStringForKey:@"target"];
            NSString *from = [osTarget cleverPushStringForKey:@"from"];
            NSString *to = [osTarget cleverPushStringForKey:@"to"];
            
            if ([platform isEqualToString:@"ios"]) {
                hasMatchingPlatform = YES;
                BOOL currentOSTargetAllowed = [self checkRelationAppVersionFilter:deviceOSVersion compareWith:target relation:operator isAllowed:TRUE compareWithFrom:from compareWithTo:to];
                if (currentOSTargetAllowed) {
                    osVersionAllowed = YES;
                    break;
                }
            }
        }
        
        if (hasMatchingPlatform && !osVersionAllowed) {
            allowed = NO;
        }
    }
    
    return allowed;
}

- (BOOL)isNotificationPermissionAllowedForBanner:(CPAppBanner *)banner {
    __block BOOL isAllowed = YES;

    if (banner.notificationPermission == CPAppBannerNotificationWithPermission || banner.notificationPermission == CPAppBannerNotificationWithoutPermission) {
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        [CleverPush areNotificationsEnabled:^(BOOL isEnabled) {
            if (banner.notificationPermission == CPAppBannerNotificationWithPermission && !isEnabled) {
                isAllowed = NO;
            }
            if (banner.notificationPermission == CPAppBannerNotificationWithoutPermission && isEnabled) {
                isAllowed = NO;
            }
            dispatch_semaphore_signal(semaphore);
        }];
        dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    }

    return isAllowed;
}

- (BOOL)bannerTimeAllowed:(CPAppBanner*)banner {
    if (banner.stopAtType == CPAppBannerStopAtTypeSpecificTime) {
        if ([banner.stopAt compare:[NSDate date]] == NSOrderedAscending) {
            return NO;
        } else {
            return YES;
        }
    } else if (banner.stopAtType == CPAppBannerStopAtTypeRelativeToDelivery) {
        if (banner.stopAtRelativeDays > 0 && [banner.id isKindOfClass:[NSString class]] && ![CPUtils isNullOrEmpty:banner.id]) {
            NSDate *firstDisplayDate = [self getBannerFirstDisplayDate:banner.id];
            if ([firstDisplayDate isKindOfClass:[NSDate class]]) {
                NSCalendar *calendar = [NSCalendar currentCalendar];
                NSDateComponents *components = [[NSDateComponents alloc] init];
                [components setDay:banner.stopAtRelativeDays];
                NSDate *expiryDate = [calendar dateByAddingComponents:components toDate:firstDisplayDate options:0];
                if (expiryDate != nil && [expiryDate compare:[NSDate date]] == NSOrderedAscending) {
                    return NO;
                }
            }
        }
        return YES;
    } else {
        return YES;
    }
}

- (BOOL)updateBannerFrequencyForBanner:(CPAppBanner *)banner {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDate *currentDate = [calendar startOfDayForDate:[NSDate date]];
    NSMutableArray *bannerRecords = [[[NSUserDefaults standardUserDefaults] objectForKey:CLEVERPUSH_BANNER_DISPLAY_INTERVAL_DATE_KEY] mutableCopy];

    if (!bannerRecords) {
        bannerRecords = [NSMutableArray array];
    }

    NSMutableDictionary *bannerRecord = [self bannerRecordForID:banner.id fromRecords:bannerRecords];

    if (bannerRecord) {
        NSDate *lastDisplayedDate = [calendar startOfDayForDate:bannerRecord[@"date"]];

        if (banner.frequency == CPAppBannerFrequencyEveryXDays) {
            NSInteger frequency = banner.everyXDays;
            NSDate *nextDisplayDate = [calendar startOfDayForDate:[self calculateNextDisplayDateFrom:lastDisplayedDate frequency:frequency]];
            if ([currentDate compare:nextDisplayDate] != NSOrderedAscending) {
                for (NSUInteger i = 0; i < bannerRecords.count; i++) {
                    NSMutableDictionary *existingBannerRecord = bannerRecords[i];
                    if ([existingBannerRecord[@"id"] isEqualToString:bannerRecord[@"id"]]) {
                        NSMutableDictionary *updatedBannerRecord = [existingBannerRecord mutableCopy];
                        updatedBannerRecord[@"date"] = currentDate;
                        bannerRecords[i] = updatedBannerRecord;
                        break;
                    }
                }
                [[NSUserDefaults standardUserDefaults] setObject:bannerRecords forKey:CLEVERPUSH_BANNER_DISPLAY_INTERVAL_DATE_KEY];
                [[NSUserDefaults standardUserDefaults] synchronize];
                return YES;
            } else {
                return NO;
            }
        }
    } else {
        if (banner.frequency == CPAppBannerFrequencyEveryXDays) {
            NSMutableDictionary *newBannerRecord = [NSMutableDictionary dictionary];
            newBannerRecord[@"id"] = banner.id;
            newBannerRecord[@"date"] = currentDate;
            [bannerRecords addObject:newBannerRecord];
            [[NSUserDefaults standardUserDefaults] setObject:bannerRecords forKey:CLEVERPUSH_BANNER_DISPLAY_INTERVAL_DATE_KEY];
            [[NSUserDefaults standardUserDefaults] synchronize];
            return YES;
        }
    }

    return YES;
}

- (NSDate *)calculateNextDisplayDateFrom:(NSDate *)lastDisplayedDate frequency:(NSInteger)frequency {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDateComponents *components = [[NSDateComponents alloc] init];

    [components setDay:frequency];
    NSDate *nextDisplayDate = [calendar dateByAddingComponents:components toDate:lastDisplayedDate options:0];

    return nextDisplayDate;
}

- (NSMutableDictionary *)bannerRecordForID:(NSString *)bannerID fromRecords:(NSArray *)records {
    for (NSMutableDictionary *record in records) {
        if ([record[@"id"] isEqualToString:bannerID]) {
            return [record mutableCopy];
        }
    }
    return nil;
}

#pragma mark - Treat null, empty, and whitespace-only subscription attribute values as empty.
- (BOOL)isSubscriptionAttributeValueEmpty:(id)value {
    if (value == nil || [value isKindOfClass:[NSNull class]]) {
        return YES;
    }

    if ([value isKindOfClass:[NSString class]]) {
        NSString *trimmedValue = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        return trimmedValue.length == 0;
    }

    if ([value isKindOfClass:[NSArray class]]) {
        return [(NSArray *)value count] == 0;
    }

    if ([value isKindOfClass:[NSDictionary class]]) {
        return [(NSDictionary *)value count] == 0;
    }

    return NO;
}

#pragma mark - check the banner triggering allowed as per selected custom attributes.
- (BOOL)checkRelationFilter:(NSString*)value compareWith:(NSString*)compareValue relation:(NSString*)relation isAllowed:(BOOL)allowed compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo {
    return [self checkRelationFilter:value compareWith:compareValue compareWithFrom:compareValue compareWithTo:compareValue relation:relation isAllowed:allowed];
}

#pragma mark - check the banner triggering allowed as per selected custom attributes.
- (BOOL)checkRelationFilter:(NSString*)value compareWith:(NSString*)compareValue compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo relation:(NSString*)relation isAllowed:(BOOL)allowed {
    if (relation == nil || compareValue == nil || value == nil) {
        allowed = NO;
    }
    if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeEquals)]) {
        if (!CHECK_FILTER_EQUAL_TO(value, compareValue)) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeGreaterThan)]) {
        if (!CHECK_FILTER_GREATER_THAN(value, compareValue)) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeLessThan)]) {
        if (!CHECK_FILTER_LESS_THAN(value, compareValue)) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeNotEqual)]) {
        if (CHECK_FILTER_EQUAL_TO(value, compareValue)) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeContains)]) {
        if ([value rangeOfString:compareValue].location == NSNotFound) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeNotContains)]) {
        if ([value rangeOfString:compareValue].location != NSNotFound) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeContainsSubstring)]) {
        if ([value rangeOfString:compareValue].location == NSNotFound) {
            allowed = NO;
        }
    }
    return allowed;
}

#pragma mark - check the banner triggering allowed as per selected version match with app version or not.
- (BOOL)checkRelationAppVersionFilter:(NSString*)value compareWith:(NSString*)compareValue relation:(NSString*)relation isAllowed:(BOOL)allowed compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo {
    return [self checkRelationAppVersionFilter:value compareWith:compareValue compareWithFrom:compareValue compareWithTo:compareValue relation:relation isAllowed:allowed];
}

#pragma mark - check the banner triggering allowed as per selected version match with app version or not.
- (BOOL)checkRelationAppVersionFilter:(NSString*)value compareWith:(NSString*)compareValue compareWithFrom:(NSString*)compareValueFrom compareWithTo:(NSString*)compareValueTo relation:(NSString*)relation isAllowed:(BOOL)allowed {
    if (relation == nil || compareValue == nil) {
        return allowed;
    }
    if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeEquals)]) {
        if (allowed && ![value isEqualToVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeGreaterThan)]) {
        if ([value isEqualOrOlderThanVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeLessThan)]) {
        if ([value isEqualOrNewerThanVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeBetween)]) {
        if (![value isBetweenVersion:compareValueFrom andVersion:compareValueTo]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeNotEqual)]) {
        if (allowed && [value isEqualToVersion:compareValue]) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeContains)]) {
        if ([value rangeOfString:compareValue].location == NSNotFound) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeNotContains)]) {
        if ([value rangeOfString:compareValue].location != NSNotFound) {
            allowed = NO;
        }
    } else if (allowed && [relation isEqualToString:filterRelationType(CPFilterRelationTypeContainsSubstring)]) {
        if ([value rangeOfString:compareValue].location == NSNotFound) {
            allowed = NO;
        }
    }
    return allowed;
}

- (BOOL)checkEventTriggerCondition:(CPAppBannerTriggerCondition *)condition
                   isMultipleEvent:(BOOL)isMultipleEvent
                      eventTriggers:(NSArray<CPAppBannerTriggerCondition *> *)triggers {
    
    if (currentEvent == nil) {
        return NO;
    }
    
    BOOL currentEventMatches = NO;
    
    for (CPAppBannerTriggerCondition *triggerCondition in triggers) {
        if (currentEvent[@"id"] != nil && [currentEvent[@"id"] isEqualToString:triggerCondition.event]) {
            if (triggerCondition.eventProperties == nil || triggerCondition.eventProperties.count == 0) {
                currentEventMatches = YES;
                break;
            } else {
                for (CPAppBannerTriggerConditionEventProperty *eventProperty in triggerCondition.eventProperties) {
                    NSString *propertyValue = [NSString stringWithFormat:@"%@", currentEvent[@"properties"][eventProperty.property]];
                    NSString *comparePropertyValue = eventProperty.value;
                    BOOL eventPropertiesMatching = [self checkRelationFilter:propertyValue
                                                           compareWith:comparePropertyValue
                                                              relation:eventProperty.relation
                                                           isAllowed:YES
                                                  compareWithFrom:comparePropertyValue
                                                      compareWithTo:comparePropertyValue];
                    if (eventPropertiesMatching) {
                        currentEventMatches = YES;
                        break;
                    }
                }
                if (currentEventMatches) {
                    break;
                }
            }
        }
    }
    
    if (!currentEventMatches) {
        return NO;
    }
    
    if (!isMultipleEvent) {
        return currentEventMatches;
    }
    
    NSMutableArray<NSDictionary *> *eventsCopy = [[NSMutableArray alloc] init];
    eventsCopy = [events mutableCopy];
    
    for (NSDictionary *triggeredEvent in eventsCopy) {
        if (triggeredEvent[@"id"] == nil || ![triggeredEvent[@"id"] isEqualToString:condition.event]) {
            continue;
        }
        if (condition.eventProperties == nil || condition.eventProperties.count == 0) {
            return YES;
        }
        
        BOOL conditionTrue = NO;
        
        for (CPAppBannerTriggerConditionEventProperty *eventProperty in condition.eventProperties) {
            NSString *propertyValue = [NSString stringWithFormat:@"%@", triggeredEvent[@"properties"][eventProperty.property]];
            NSString *comparePropertyValue = eventProperty.value;
            BOOL eventPropertiesMatching = [self checkRelationFilter:propertyValue
                                                       compareWith:comparePropertyValue
                                                          relation:eventProperty.relation
                                                       isAllowed:YES
                                              compareWithFrom:comparePropertyValue
                                                  compareWithTo:comparePropertyValue];
            if (eventPropertiesMatching) {
                conditionTrue = YES;
                break;
            }
        }

        if (conditionTrue) {
            return YES;
        }
    }

    return NO;
}

- (BOOL)checkDeepLinkTriggerCondition:(CPAppBannerTriggerCondition *)condition {
    NSArray *urls = [CPAppBannerModuleInstance getBannersForDeepLink];

    for (NSString *urlString in urls) {
        if (![CPUtils isNullOrEmpty:urlString] && ![CPUtils isNullOrEmpty:condition.deepLinkUrl]) {
            NSString *trimmedUrlString = [self normalizedDeepLinkUrl:urlString];
            NSString *trimmedDeepLinkUrl = [self normalizedDeepLinkUrl:condition.deepLinkUrl];

            if ([trimmedUrlString caseInsensitiveCompare:trimmedDeepLinkUrl] == NSOrderedSame) {
                return YES;
            }

            NSString *prefix = [[trimmedDeepLinkUrl lowercaseString] stringByAppendingString:@"/"];
            if (prefix.length > 1 && [[trimmedUrlString lowercaseString] hasPrefix:prefix]) {
                return YES;
            }
        }
    }
    return NO;
}

- (NSString *)normalizedDeepLinkUrl:(NSString *)urlString {
    NSString *result = [urlString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange queryRange = [result rangeOfString:@"?"];
    if (queryRange.location != NSNotFound) {
        result = [result substringToIndex:queryRange.location];
    }
    NSRange fragmentRange = [result rangeOfString:@"#"];
    if (fragmentRange.location != NSNotFound) {
        result = [result substringToIndex:fragmentRange.location];
    }
    while ([result hasSuffix:@"/"]) {
        result = [result substringToIndex:result.length - 1];
    }
    return result;
}

- (BOOL)checkDaysSinceInstallationTriggerCondition:(CPAppBannerTriggerCondition *)condition {
    NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
    NSDate *installationDate = [userDefaults objectForKey:CLEVERPUSH_APP_INSTALLATION_DATE_KEY];

    if (installationDate == nil || [installationDate isKindOfClass:[NSNull class]]) {
        return NO;
    }

    NSInteger daysSinceInstallation = [CPUtils daysBetweenDate:installationDate andDate:[NSDate date]];
    if (daysSinceInstallation >= condition.days) {
        return YES;
    }

    return NO;
}

#pragma mark - Create banners based on conditional attributes within the objects
- (void)createBanners:(NSMutableArray*)banners {
    NSMutableArray *bannersCopy = [banners mutableCopy];

    for (CPAppBanner* banner in bannersCopy) {
        if (banner.frequency == CPAppBannerFrequencyOnce && [self isBannerShown:banner.id]) {
            continue;
        }

        if (banner.triggerType == CPAppBannerTriggerTypeConditions) {
            BOOL triggers = NO;
            for (CPAppBannerTrigger *trigger in banner.triggers) {
                BOOL triggerTrue = YES;
                for (CPAppBannerTriggerCondition *condition in trigger.conditions) {
                    // true by default to make the AND check work
                    BOOL conditionTrue = YES;
                    if (condition.type == CPAppBannerTriggerConditionTypeDuration) {
                        banner.delaySeconds = condition.seconds;
                        conditionTrue = YES;
                    } else if (condition.type == CPAppBannerTriggerConditionTypeSessions) {
                        if (condition.relation != nil && [condition.relation isEqualToString:@"lt"]) {
                            conditionTrue = sessions < condition.sessions;
                        } else {
                            conditionTrue = sessions > condition.sessions;
                        }
                    } else if (condition.type == CPAppBannerTriggerConditionTypeEvent && condition.event != nil && events != nil) {
                        NSUInteger eventConditionCount = 1;
                        NSMutableArray<CPAppBannerTriggerCondition *> *eventTriggers = [NSMutableArray array];
                        
                        for (CPAppBannerTriggerCondition *triggerCondition in trigger.conditions) {
                            if (triggerCondition.type == CPAppBannerTriggerConditionTypeEvent && condition.event != nil && events != nil) {
                                [eventTriggers addObject:triggerCondition];
                            }
                        }

                        eventConditionCount = eventTriggers.count;
                        BOOL isMultipleEvent = eventConditionCount > 1;

                        conditionTrue = [self checkEventTriggerCondition:condition isMultipleEvent:isMultipleEvent eventTriggers:eventTriggers];
                    }  else if (condition.type == CPAppBannerTriggerConditionTypeDeepLink) {
                        conditionTrue = [self checkDeepLinkTriggerCondition:condition];
                    } else if (condition.type == CPAppBannerTriggerConditionTypeDaysSinceInitialization) {
                        conditionTrue = [self checkDaysSinceInstallationTriggerCondition:condition];
                    } else {
                        conditionTrue = NO;
                    }

                    if (!conditionTrue) {
                        triggerTrue = NO;
                        break;
                    }
                }

                if (triggerTrue) {
                    triggers = YES;
                    break;
                }
            }

            if (!triggers) {
                continue;
            }
        }

        BOOL contains = NO;
        NSMutableArray<CPAppBanner*> *bannersCopy = [[self getActiveBanners] mutableCopy];
        for (CPAppBanner* tryBanner in bannersCopy) {
            if ([tryBanner.id isEqualToString:banner.id]) {
                contains = YES;
                break;
            }
        }

        if (!contains) {
            [activeBanners addObject:banner];
        }
    }
}

#pragma mark - Validate push notification banner trigger.
- (void)validatePushBannerTrigger:(CPAppBanner*)banner force:(BOOL)force notificationId:(NSString*)notificationId {
    BOOL triggers = NO;
    BOOL isTriggerCondition = NO;
    BOOL isTargetEvent = NO;
    BOOL targetEvents = YES;
    int delaySeconds = 0;

    if (banner.triggerType == CPAppBannerTriggerTypeConditions) {
        isTriggerCondition = YES;
        for (CPAppBannerTrigger *trigger in banner.triggers) {
            BOOL triggerTrue = YES;
            for (CPAppBannerTriggerCondition *condition in trigger.conditions) {
                BOOL conditionTrue = YES;
                if (condition.type == CPAppBannerTriggerConditionTypeDuration) {
                    delaySeconds = condition.seconds;
                } else if (condition.type == CPAppBannerTriggerConditionTypeSessions) {
                    if (condition.relation != nil && [condition.relation isEqualToString:@"lt"]) {
                        conditionTrue = sessions < condition.sessions;
                    } else {
                        conditionTrue = sessions > condition.sessions;
                    }
                } else if (condition.type == CPAppBannerTriggerConditionTypeEvent && condition.event != nil && events != nil) {
                    NSUInteger eventConditionCount = 1;
                    NSMutableArray<CPAppBannerTriggerCondition *> *eventTriggers = [NSMutableArray array];

                    for (CPAppBannerTriggerCondition *triggerCondition in trigger.conditions) {
                        if (triggerCondition.type == CPAppBannerTriggerConditionTypeEvent) {
                            [eventTriggers addObject:triggerCondition];
                        }
                    }

                    eventConditionCount = eventTriggers.count;
                    BOOL isMultipleEvent = eventConditionCount > 1;

                    conditionTrue = [self checkEventTriggerCondition:condition
                                                      isMultipleEvent:isMultipleEvent
                                                         eventTriggers:eventTriggers];
                } else if (condition.type == CPAppBannerTriggerConditionTypeDeepLink) {
                    conditionTrue = [self checkDeepLinkTriggerCondition:condition];
                } else if (condition.type == CPAppBannerTriggerConditionTypeDaysSinceInitialization) {
                    conditionTrue = [self checkDaysSinceInstallationTriggerCondition:condition];
                } else {
                    conditionTrue = NO;
                }

                if (!conditionTrue) {
                    triggerTrue = NO;
                    break;
                }
            }

            if (triggerTrue) {
                triggers = YES;
                break;
            }
        }
    }

    if (banner.eventFilters && banner.eventFilters.count > 0) {
        isTargetEvent = YES;
        targetEvents = [self bannerTargetingWithEventFiltersAllowed:banner];
    }

    if (isTriggerCondition && isTargetEvent) {
        if (!targetEvents || !triggers) {
            [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping Notification Banner %@ because: Trigger and Target Event not satisfied", banner.id]];
            return;
        }
    } else if (isTriggerCondition) {
        if (!triggers) {
            [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping Notification Banner %@ because: Trigger not satisfied", banner.id]];
            return;
        }
    } else if (isTargetEvent) {
        if (!targetEvents) {
            [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping Notification Banner %@ because: Target Event not satisfied", banner.id]];
            return;
        }
    }

    NSDate *now = [NSDate date];
    NSTimeInterval delay = 0;
    if (banner.startAt != nil && [banner.startAt compare:now] == NSOrderedDescending) {
        NSTimeInterval startAtDelay = [banner.startAt timeIntervalSinceDate:now];
        delay = startAtDelay + delaySeconds;
    } else {
        delay = delaySeconds;
    }

    if (delay > 0) {
        dispatch_time_t dispatchTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC * delay));
        dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        dispatch_after(dispatchTime, queue, ^(void) {
            [self showBanner:banner force:force notificationId:notificationId];
        });
    } else {
        [self showBanner:banner force:force notificationId:notificationId];
    }
}

#pragma mark - manage the schedule to display the banner at a specific time
- (void)scheduleBanners {
    if ([self getBannersDisabled]) {
        NSMutableArray<CPAppBanner*> *bannersCopy = [activeBanners mutableCopy];
        for (CPAppBanner* banner in bannersCopy) {
            [pendingBanners addObject:banner];
        }
        [activeBanners removeObjectsInArray:pendingBanners];
        return;
    }

    NSArray<CPAppBanner *> *activeBanners = [self getActiveBanners];

    if (currentEventId != nil && ![currentEventId isKindOfClass:[NSNull class]] && ![currentEventId isEqualToString:@""]) {
        [self scheduleBannersForEvent:currentEventId fromActiveBanners:activeBanners];
    } else {
        [self scheduleBannersForNoEventFromActiveBanners:activeBanners];
    }
    
    if (currentEvent != nil) {
        currentEvent = [[NSMutableDictionary alloc] init];
    }
}

- (void)scheduleBannersForEvent:(NSString *)eventId fromActiveBanners:(NSArray<CPAppBanner *> *)activeBanners {
    NSMutableArray<CPAppBanner*> *bannersCopy = [activeBanners mutableCopy];
    BOOL shouldDisplayBanner = NO;
    for (CPAppBanner* banner in bannersCopy) {
        for (CPAppBannerTrigger *trigger in banner.triggers) {
            for (CPAppBannerTriggerCondition *condition in trigger.conditions) {
                if ([condition.event isEqualToString:eventId]) {
                    shouldDisplayBanner = YES;
                    break;
                }
            }
            if (shouldDisplayBanner) {
                break;
            }
        }

        if (!shouldDisplayBanner) {
            for (CPAppBannerEventFilters *filter in banner.eventFilters) {
                if ([filter.event isEqualToString:eventId]) {
                    shouldDisplayBanner = YES;
                    break;
                }
            }
        }

        if (shouldDisplayBanner) {
            NSTimeInterval delay = [self calculateDelayForBanner:banner];
            [self scheduleBannerDisplay:banner withDelaySeconds:delay];
        }
    }
}

- (void)scheduleBannersForNoEventFromActiveBanners:(NSArray<CPAppBanner *> *)activeBanners {
        NSMutableArray<CPAppBanner*> *bannersCopy = [activeBanners mutableCopy];
        for (CPAppBanner* banner in bannersCopy) {
            NSTimeInterval delay = [self calculateDelayForBanner:banner];
            [self scheduleBannerDisplay:banner withDelaySeconds:delay];
        }
}

- (NSTimeInterval)calculateDelayForBanner:(CPAppBanner *)banner {
    if (!banner.startAt || [banner.startAt compare:[NSDate date]] == NSOrderedAscending) {
        return banner.delaySeconds;
    } else {
        NSTimeInterval startAtDelay = [banner.startAt timeIntervalSinceNow];
        return startAtDelay + banner.delaySeconds;
    }
}

- (void)scheduleBannerDisplay:(CPAppBanner *)banner withDelaySeconds:(NSTimeInterval)delay {
    [CPAppBannerViewController preloadImagesForBanner:banner];
    
    dispatch_time_t dispatchTime = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * delay);
    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);

    dispatch_after(dispatchTime, queue, ^(void) {
        [self showBanner:banner force:NO];
    });
}

#pragma mark - show banner with the call back of the send banner event "clicked", "delivered"
- (void)showBanner:(CPAppBanner*)banner force:(BOOL)force {
    [self showBanner:banner force:force notificationId:nil];
}

- (void)showBanner:(CPAppBanner*)banner force:(BOOL)force notificationId:(NSString*)notificationId {
    dispatch_async(dispatch_get_main_queue(), ^(void) {
        if (!force) {
            if (banner.frequency == CPAppBannerFrequencyOnce && [self isBannerShown:banner.id]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: already shown", banner.id]];
                return;
            }

            if (banner.status == CPAppBannerStatusDraft && ![CleverPush getAppBannerDraftsEnabled]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: status is draft", banner.id]];
                return;
            }

            if (![self bannerTargetingAllowed:banner]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: targeting not allowed", banner.id]];
                return;
            }

            if (![self bannerTargetingWithEventFiltersAllowed:banner]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: event filters not allowed", banner.id]];
                return;
            }

            if (![self bannerTimeAllowed:banner]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: date is after stop date", banner.id]];
                return;
            }

            if (banner.frequency == CPAppBannerFrequencyEveryXDays && ![self updateBannerFrequencyForBanner:banner]) {
                [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping banner %@ because: every_x_days frequency", banner.id]];
                return;
            }
            
            if ([CPUtils isNullOrEmpty:notificationId]) {
                if (![self isBannerPerEachSessionAllowed]) {
                    int appBannerPerEachSessionValue = [CPAppBannerModuleInstance getAppBannerPerEachSessionValue];
                    [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping Banner %@ because: AppBannerPerEachSession limit reached (limit: %d)", banner.id, appBannerPerEachSessionValue]];
                    return;
                }
                
                if (![self isBannerPerDayAllowed]) {
                    int appBannerPerDayValue = [CPAppBannerModuleInstance getAppBannerPerDayValue];
                    [CPLog debug:@"%@", [NSString stringWithFormat:@"Skipping Banner %@ because: AppBannerPerDay limit reached (limit: %d)", banner.id, appBannerPerDayValue]];
                    return;
                }
            }
        }

        [CPAppBannerViewController preloadImagesForBanner:banner];
        NSBundle *bundle = [CPUtils getAssetsBundle];
        CPAppBannerViewController *appBannerViewController;
        if (bundle) {
            appBannerViewController = [[CPAppBannerViewController alloc] initWithNibName:@"CPAppBannerViewController" bundle:bundle];
        } else {
            appBannerViewController = [[CPAppBannerViewController alloc] initWithNibName:@"CPAppBannerViewController" bundle:[NSBundle mainBundle]];
        }

        __strong CPAppBannerActionBlock callbackBlock = ^(CPAppBannerAction* action) {
            NSString *voucherCode;
            
            CPAppBannerActionBlock openedCallback = nil;
            @synchronized(callbackLock) {
                openedCallback = handleBannerOpened;
            }
            if (openedCallback && action) {
                if (action && action.url && ([action.url.absoluteString isEqualToString:@""] || [action.url.absoluteString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length == 0)) {
                    action.url = nil;
                }
                openedCallback(action);
            }

            voucherCode = [CPUtils valueForKey:banner.id inDictionary:[CPAppBannerModuleInstance getCurrentVoucherCodePlaceholder]];

            if (action && [action.type isEqualToString:@"url"] && action.url != nil && action.openBySystem) {
                if (![CPUtils isNullOrEmpty:voucherCode]) {
                    action.url = [CPUtils replaceAndEncodeURL:action.url withReplacement:voucherCode];
                }
                [CPUtils tryOpenURL:action.url];
            }

            if (action && [action.type isEqualToString:@"subscribe"]) {
                [CPUtils handleSubscribeActionWithCallback:^(BOOL success) {
                    if (success) {
                        [CleverPush subscribe];
                    }
                }];
            }

            if (action && [action.type isEqualToString:@"addTags"]) {
                [CleverPush addSubscriptionTags:action.tags];
            }

            if (action && [action.type isEqualToString:@"removeTags"]) {
                [CleverPush removeSubscriptionTags:action.tags];
            }

            if (action && [action.type isEqualToString:@"addTopics"]) {
                NSMutableArray *topics = [NSMutableArray arrayWithArray:[CleverPush getSubscriptionTopics]];
                for (NSString *topic in action.topics) {
                    if (![topics containsObject:topic]) {
                        if (topic != nil && ![topic isKindOfClass:[NSNull class]] && [topic isKindOfClass:[NSString class]]) {
                            [topics addObject:topic];
                        }
                    }
                }
                [CleverPush setSubscriptionTopics:topics];
            }

            if (action && [action.type isEqualToString:@"removeTopics"]) {
                NSMutableArray *topics = [NSMutableArray arrayWithArray:[CleverPush getSubscriptionTopics]];
                for (NSString *topic in action.topics) {
                    if ([topics containsObject:topic]) {
                        [topics removeObject:topic];
                    }
                }
                [CleverPush setSubscriptionTopics:topics];
            }

            if (action && [action.type isEqualToString:@"setAttribute"]) {
                [CleverPush setSubscriptionAttribute:action.attributeId value:action.attributeValue];
            }

            if (action && [action.type isEqualToString:@"copyToClipboard"]) {
                UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
                pasteboard.string = action.name;
                if (![CPUtils isNullOrEmpty:voucherCode]) {
                    pasteboard.string = voucherCode;
                }
            }

            if (action && [action.type isEqualToString:@"geoLocation"]) {
                Class cleverPushLocationClass = NSClassFromString(@"CleverPushLocation");

                if (cleverPushLocationClass) {
                    SEL selector = NSSelectorFromString(@"requestLocationPermission");

                    if ([cleverPushLocationClass respondsToSelector:selector]) {
                        [cleverPushLocationClass performSelector:selector withObject:nil afterDelay:0];
                    }
                } else {
                    [CPLog error:@"CleverPushLocation framework not found. Please ensure that CleverPushLocation framework is correctly integrated."];
                }
            }

            if (action && [action.type isEqualToString:@"trackEvent"]) {
                if (action.eventData.count > 0) {
                    if (action.eventProperties.count > 0) {
                        NSMutableDictionary *propertiesDict = [NSMutableDictionary dictionary];
                        for (NSDictionary *obj in action.eventProperties) {
                            NSString *key = [obj objectForKey:@"property"];
                            id value = [obj objectForKey:@"value"];
                            if (key && value) {
                                [propertiesDict setObject:value forKey:key];
                            }
                        }
                        [CleverPush trackEvent:[action.eventData objectForKey:@"name"] properties:propertiesDict];
                    } else {
                        if (![CPUtils isNullOrEmpty:[action.eventData objectForKey:@"name"]]) {
                            [CleverPush trackEvent:[action.eventData objectForKey:@"name"]];
                        }
                    }
                }
            }
        };
        [appBannerViewController setActionCallback:callbackBlock];

        [self setBannerIsShown:banner];

        BOOL shouldUpdateBanners = [CPUtils isNullOrEmpty:currentEventId] || banner.frequency != CPAppBannerFrequencyEveryTrigger;

        if (shouldUpdateBanners) {
            NSMutableArray *bannersCopy = [[NSMutableArray alloc] init];
            NSMutableArray *activeBannersCopy = [[NSMutableArray alloc] init];
            
            for (CPAppBanner *banner in banners) {
                if (banner.frequency == CPAppBannerFrequencyEveryTrigger) {
                    [bannersCopy addObject:banner];
                }
            }
            
            for (CPAppBanner *banner in activeBanners) {
                if (banner.frequency == CPAppBannerFrequencyEveryTrigger) {
                    [activeBannersCopy addObject:banner];
                }
            }
            
            [banners removeObject:banner];
            [activeBanners removeObject:banner];
            
            if (bannersCopy.count > 0) {
                banners = [bannersCopy mutableCopy];
            }
            if (activeBannersCopy.count > 0) {
                activeBanners = [activeBannersCopy mutableCopy];
            }
        } else {
            currentEventId = @"";
        }

        [self presentAppBanner:appBannerViewController banner:banner notificationId:notificationId force:force];
    });
}

- (void)showNextActivePendingBanner:(CPAppBanner*)banner {
    currentScreenIndex = 0;
    [activePendingBanners removeObject:banner];
    if (activePendingBanners.count != 0) {
        [self showBanner:activePendingBanners.firstObject force:NO];
    }
}

- (void)presentAppBanner:(CPAppBannerViewController*)appBannerViewController banner:(CPAppBanner*)banner force:(BOOL)force {
    [self presentAppBanner:appBannerViewController banner:banner notificationId:nil force:force];
}

- (void)presentAppBanner:(CPAppBannerViewController*)appBannerViewController banner:(CPAppBanner*)banner notificationId:(NSString*)notificationId force:(BOOL)force{
    BOOL hasDisplayCallback = NO;
    @synchronized(callbackLock) {
        hasDisplayCallback = (handleBannerDisplayed != nil);
    }
    
    if ([CleverPush popupVisible] && !hasDisplayCallback) {
        [activePendingBanners addObject:banner];
        return;
    }

    [[NSUserDefaults standardUserDefaults] setBool:true forKey:CLEVERPUSH_APP_BANNER_VISIBLE_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];
    appBannerViewController.data = banner;

    CPAppBannerClosedBlock closedCallback = nil;
    @synchronized(callbackLock) {
        closedCallback = handleBannerClosed;
    }
    if (closedCallback) {
        appBannerViewController.handleBannerClosed = closedCallback;
    }
    
    [CPAppBannerViewController preloadImagesForBanner:banner];

    CPAppBannerDisplayBlock displayCallback = nil;
    @synchronized(callbackLock) {
        displayCallback = handleBannerDisplayed;
    }
    
    if (displayCallback) {
        displayCallback(appBannerViewController);
        if (banner.stopAtType == CPAppBannerStopAtTypeRelativeToDelivery) {
            [self setBannerFirstDisplayDate:banner];
        }
    } else if (appBannersNonBlocking) {
        [self presentNonBlockingBanner:appBannerViewController banner:banner notificationId:notificationId force:force];
    } else {
        [self presentBlockingBanner:appBannerViewController banner:banner notificationId:notificationId force:force];
    }

    if (banner.dismissType == CPAppBannerDismissTypeTimeout) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * (long)banner.dismissTimeout), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(void) {
            [appBannerViewController onDismiss];
        });
    }
    [self sendBannerEvent:@"delivered" forBanner:banner forScreen:nil forButtonBlock:nil forImageBlock:nil blockType:nil];

    CPAppBannerShownBlock shownCallback = nil;
    @synchronized(callbackLock) {
        shownCallback = handleBannerShown;
    }
    if (shownCallback) {
        shownCallback(banner);
    }
}

#pragma mark - Non-blocking banner presentation (child VC of top view controller)
- (void)presentNonBlockingBanner:(CPAppBannerViewController*)appBannerViewController banner:(CPAppBanner*)banner notificationId:(NSString*)notificationId force:(BOOL)force {
    if (!force && [CPUtils isNullOrEmpty:notificationId]) {
        [self incrementSessionBannerCount];
        [self incrementDailyBannerCount];
    }
    
    UIViewController *hostVC = [CleverPush topViewController];
    BOOL alertOnTop = NO;
    while ([hostVC isKindOfClass:[UIAlertController class]] && hostVC.presentingViewController) {
        alertOnTop = YES;
        hostVC = hostVC.presentingViewController;
    }
    if (!hostVC) {
        return;
    }

    BOOL attachToWindow = (alertOnTop && hostVC.view.window != nil);
    UIView *overlayHostView = attachToWindow ? hostVC.view.window : hostVC.view;

    CPAppBannerPassthroughView *overlay = [[CPAppBannerPassthroughView alloc] initWithFrame:overlayHostView.bounds];
    overlay.backgroundColor = [UIColor clearColor];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    if (!attachToWindow) {
        [hostVC addChildViewController:appBannerViewController];
    }
    appBannerViewController.view.frame = overlay.bounds;
    appBannerViewController.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    appBannerViewController.view.alpha = 0.0;
    [overlay addSubview:appBannerViewController.view];
    if (!attachToWindow) {
        [appBannerViewController didMoveToParentViewController:hostVC];
    }

    [overlayHostView addSubview:overlay];
    activeBannerOverlay = overlay;
    activeNonBlockingBannerController = appBannerViewController;

    __weak CPAppBannerPassthroughView *weakOverlay = overlay;
    __weak CPAppBannerViewController *weakBannerVC = appBannerViewController;

    if ([banner.contentType isEqualToString:@"html"]) {
        appBannerViewController.htmlTouchableRectsDidChangeBlock = ^(NSArray<NSValue *> *rects) {
            weakOverlay.webViewTouchableRects = rects;
        };
    }

    [appBannerViewController finishSetup];
    if (!appBannerViewController.isPreloading) {
        [appBannerViewController.cardCollectionView reloadData];
        [appBannerViewController setBackground];
    }

    appBannerViewController.view.backgroundColor = [UIColor clearColor];

    if ([banner.contentType isEqualToString:@"html"]) {
        overlay.bannerContainerView = appBannerViewController.webView;
        overlay.closeButtonView = appBannerViewController.htmlCloseButton;
        overlay.htmlTouchPassthroughEnabled = YES;
        overlay.webViewTouchableRects = @[[NSValue valueWithCGRect:appBannerViewController.webView.bounds]];
    } else {
        overlay.bannerContainerView = appBannerViewController.bannerContainer;
        overlay.closeButtonView = appBannerViewController.btnClose;
    }
    [UIView animateWithDuration:0.3 animations:^{
        appBannerViewController.view.alpha = 1.0;
    }];

    appBannerViewController.windowDismissBlock = ^{
        if (weakBannerVC.parentViewController != nil) {
            [weakBannerVC willMoveToParentViewController:nil];
        }
        [weakOverlay removeFromSuperview];
        if (weakBannerVC.parentViewController != nil) {
            [weakBannerVC removeFromParentViewController];
        }
        activeBannerOverlay = nil;
        activeNonBlockingBannerController = nil;
    };

    if (banner.stopAtType == CPAppBannerStopAtTypeRelativeToDelivery) {
        [self setBannerFirstDisplayDate:banner];
    }
}

#pragma mark - Blocking banner presentation (default modal)
- (void)presentBlockingBanner:(CPAppBannerViewController*)appBannerViewController banner:(CPAppBanner*)banner notificationId:(NSString*)notificationId force:(BOOL)force {
    if (!force && [CPUtils isNullOrEmpty:notificationId]) {
        [self incrementSessionBannerCount];
        [self incrementDailyBannerCount];
    }

    UIViewController *topController = [CleverPush topViewController];
    if (!topController) {
        return;
    }

    [appBannerViewController setModalPresentationStyle:[CPUtils appBannerPresentationStyleForPresenter:topController]];
    [appBannerViewController setModalTransitionStyle:UIModalTransitionStyleCrossDissolve];
    appBannerViewController.view.alpha = 0.0;
    [topController presentViewController:appBannerViewController animated:NO completion:^{
        [appBannerViewController finishSetup];
        if (!appBannerViewController.isPreloading) {
            [appBannerViewController.cardCollectionView reloadData];
            [appBannerViewController setBackground];
            [UIView animateWithDuration:0.3 animations:^{
                appBannerViewController.view.alpha = 1.0;
            }];
        }
        if (banner.stopAtType == CPAppBannerStopAtTypeRelativeToDelivery) {
            [self setBannerFirstDisplayDate:banner];
        }
    }];
}

#pragma mark - track the record of the banner callback events by calling an api (app-banner/event/@"event-name")
- (void)sendBannerEvent:(NSString*)event forBanner:(CPAppBanner*)banner forScreen:(CPAppBannerCarouselBlock*)screen forButtonBlock:(CPAppBannerButtonBlock*)block forImageBlock:(CPAppBannerImageBlock*)image blockType:(NSString*)type {
    [self sendBannerEvent:event forBanner:banner forScreen:screen forButtonBlock:block forImageBlock:image blockType:type withCustomData:nil];
}

- (void)sendBannerEvent:(NSString*)event forBanner:(CPAppBanner*)banner forScreen:(CPAppBannerCarouselBlock*)screen forButtonBlock:(CPAppBannerButtonBlock*)block forImageBlock:(CPAppBannerImageBlock*)image blockType:(NSString*)type withCustomData:(NSMutableDictionary*)customData {
    if (!trackingEnabled) {
        [CPLog debug:@"sendBannerEvent: not sending event because tracking has been disabled."];
        return;
    }

    if ([CPUtils isNullOrEmpty:banner.channel]) {
        [CPLog error:@"CleverPush: sendBannerEvent: channelId is nil or empty, skipping API call"];
        return;
    }

    NSMutableURLRequest* request = [[CleverPushHTTPClient sharedClient] requestWithMethod:HTTP_POST path:[NSString stringWithFormat:@"app-banner/event/%@", event]];

    NSString* subscriptionId = nil;
    if ([CleverPush isSubscribed]) {
        subscriptionId = [CleverPush getSubscriptionId];
    } else {
        [CPLog debug:@"CPAppBannerModuleInstance: sendBannerEvent: There is no subscription for CleverPush SDK."];
    }
    NSMutableDictionary* dataDic = [[NSMutableDictionary alloc]init];
    if (banner.testId != nil) {
        dataDic = [[NSMutableDictionary dictionaryWithObjectsAndKeys:
                    banner.id, @"bannerId",
                    banner.channel, @"channelId",
                    banner.testId, @"testId",
                    subscriptionId, @"subscriptionId",
                    nil] mutableCopy];
    } else {
        dataDic = [[NSMutableDictionary dictionaryWithObjectsAndKeys:
                    banner.id, @"bannerId",
                    banner.channel, @"channelId",
                    subscriptionId, @"subscriptionId",
                    nil] mutableCopy];
    }

    if ([event isEqualToString:@"clicked"]) {
        if ([type isEqualToString:@"button"]) {
            if (block != nil) {
                if (block.id != nil) {
                    [dataDic setObject:block.id forKey:@"blockId"];
                }
                if ((banner.screens != nil && banner.screens.count > 0) && banner.multipleScreensEnabled) {
                    [dataDic setObject:banner.screens[currentScreenIndex].id forKey:@"screenId"];
                }
                dataDic[@"isElementAlreadyClicked"] = @(block.isButtonClicked);
            }
        } else  if ([type isEqualToString:@"image"]) {
            if (image != nil) {
                if (image.id != nil) {
                    [dataDic setObject:image.id forKey:@"blockId"];
                }
                if ((banner.screens != nil && banner.screens.count > 0) && banner.multipleScreensEnabled) {
                    [dataDic setObject:banner.screens[currentScreenIndex].id forKey:@"screenId"];
                }
                dataDic[@"isElementAlreadyClicked"] = @(image.isimageClicked);
            }
        } else if (customData != nil && customData.count > 0) {
            if (![CPUtils isNullOrEmpty:[customData valueForKey:@"buttonId"]]) {
                [dataDic setObject:[customData valueForKey:@"buttonId"] forKey:@"blockId"];
                dataDic[@"isElementAlreadyClicked"] = @(false);
            }
        }

        [CPLog info:@"sendBannerEvent: %@ %@", event, dataDic];
        NSData* postData = [NSJSONSerialization dataWithJSONObject:dataDic options:0 error:nil];
        [request setHTTPBody:postData];
        [CleverPush enqueueRequest:request onSuccess:^(NSDictionary* result) {
            if (customData == nil && customData.count == 0) {
                ([type isEqualToString:@"button"]) ? (block.isButtonClicked = YES) : (image.isimageClicked = YES);

                if ([dataDic valueForKey:@"screenId"] != nil && ![[dataDic valueForKey:@"screenId"]  isEqual: @""]) {
                    if (screen.id != nil) {
                        screen.isScreenClicked = true;
                    }
                }
            }
        } onFailure:nil withRetry:NO];
    } else {
        if (banner.multipleScreensEnabled) {
            dataDic[@"isScreenAlreadyShown"] = @(banner.screens[currentScreenIndex].isScreenAlreadyShown);
            [dataDic setObject:banner.screens[currentScreenIndex].id forKey:@"screenId"];
        } else {
            dataDic[@"isScreenAlreadyShown"] = @(false);
        }

        [CPLog info:@"sendBannerEvent: %@ %@", event, dataDic];
        NSData* postData = [NSJSONSerialization dataWithJSONObject:dataDic options:0 error:nil];
        [request setHTTPBody:postData];
        [CleverPush enqueueRequest:request onSuccess:^(NSDictionary* result) {
            if (banner.multipleScreensEnabled) {
                banner.screens[currentScreenIndex].isScreenAlreadyShown = true;
            }
        } onFailure:nil withRetry:NO];
    }
}

#pragma mark - Apps can disable banners for a certain time and enable them later again (e.g. when user is currently watching a video)
- (void)loadBannersDisabled {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    [self setBannersDisabled:[userDefaults boolForKey:CLEVERPUSH_APP_BANNERS_DISABLED_KEY]];
}

- (void)saveBannersDisabled {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    [userDefaults setBool:[self getBannersDisabled] forKey:CLEVERPUSH_APP_BANNERS_DISABLED_KEY];
    [userDefaults synchronize];
}

- (void)disableBanners {
    [self setBannersDisabled:YES];
    [self saveBannersDisabled];
}

- (void)enableBanners {
    [self setBannersDisabled:NO];
    [self saveBannersDisabled];
    if ([self getPendingBanners] && [[self getPendingBanners] count] > 0) {
        [activeBanners addObjectsFromArray:[self getPendingBanners]];
        [self setPendingBanners:[[NSMutableArray alloc] init]];
        [self scheduleBanners];
    }
}

- (void)setTrackingEnabled:(BOOL)enabled {
    trackingEnabled = enabled;
}

- (void)setAppBannersNonBlocking:(BOOL)nonBlocking {
    appBannersNonBlocking = nonBlocking;
}

- (BOOL)getAppBannersNonBlocking {
    return appBannersNonBlocking;
}

- (void)setCurrentEventId:(NSString*)eventId {
    currentEventId = eventId;
}

#pragma mark - Group array of objects by dates and alphabets.
- (NSArray *)sortArrayByDateAndAlphabet:(NSArray *)array {
    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    [dateFormatter setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss.SSSZ"];

    NSArray *sortedArray = [array sortedArrayUsingComparator:^NSComparisonResult(id bannerElement1, id bannerElement2) {
        NSDate *bannerStartdate1;
        NSDate *bannerStartdate2;
        NSComparisonResult result = NSOrderedSame;

        if (bannerElement1[@"startAt"] != nil && ![bannerElement1[@"startAt"] isKindOfClass:[NSNull class]]) {
            bannerStartdate1 = [dateFormatter dateFromString:bannerElement1[@"startAt"]];
        }
        if (bannerElement2[@"startAt"] != nil && ![bannerElement2[@"startAt"] isKindOfClass:[NSNull class]]) {
            bannerStartdate2 = [dateFormatter dateFromString:bannerElement2[@"startAt"]];
        }
        if (bannerStartdate1 != nil && bannerStartdate2 != nil) {
            result = [bannerStartdate1 compare:bannerStartdate2];
            NSString *bannerName1;
            NSString *bannerName2;
            if (result == NSOrderedSame) {
                if  (bannerElement1[@"name"] != nil && ![bannerElement1[@"name"] isKindOfClass:[NSNull class]]) {
                    bannerName1 = bannerElement1[@"name"];
                }
                if (bannerElement2[@"name"] != nil && ![bannerElement2[@"name"] isKindOfClass:[NSNull class]]) {
                    bannerName2 = bannerElement2[@"name"];
                }
                if (bannerName1 != nil && bannerName2 != nil) {
                    result = [bannerName1 compare:bannerName2];
                }
            }
        }
        return result;
    }];
    return sortedArray;
}

#pragma mark - Get voucher code from appBanner
+ (void)setCurrentVoucherCodePlaceholder:(NSMutableDictionary *)voucherCode {
    currentVoucherCodePlaceholder = voucherCode;
}

+  (NSMutableDictionary*)getCurrentVoucherCodePlaceholder {
    return currentVoucherCodePlaceholder;
}

#pragma mark - Set app banner display session & day values
+ (void)setAppBannerPerEachSessionValue:(int)sessionValue {
    appBannerPerEachSessionValue = sessionValue;
}

+ (void)setAppBannerPerDayValue:(int)dayValue {
    appBannerPerDayValue = dayValue;
}

#pragma mark - Get app banner display session & day values
+ (int)getAppBannerPerEachSessionValue {
    return appBannerPerEachSessionValue;
}

+ (int)getAppBannerPerDayValue {
    return appBannerPerDayValue;
}

#pragma mark - Banner display count management
- (BOOL)isBannerPerEachSessionAllowed {
    int appBannerPerEachSessionValue = [CPAppBannerModuleInstance getAppBannerPerEachSessionValue];
    if (appBannerPerEachSessionValue > 0) {
        NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
        int sessionCount = (int)[userDefaults integerForKey:CLEVERPUSH_APP_BANNER_PER_SESSION_COUNT_KEY];
        if (sessionCount >= appBannerPerEachSessionValue) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)isBannerPerDayAllowed {
    int appBannerPerDayValue = [CPAppBannerModuleInstance getAppBannerPerDayValue];
    if (appBannerPerDayValue > 0) {
        NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
        NSString* todayString = [CPUtils getCurrentTimestampWithFormat:@"yyyy-MM-dd"];
        NSString* savedDate = [userDefaults stringForKey:CLEVERPUSH_APP_BANNER_PER_DAY_DATE_KEY];
        int dailyCount = (int)[userDefaults integerForKey:CLEVERPUSH_APP_BANNER_PER_DAY_COUNT_KEY];
        
        if (savedDate && [savedDate isEqualToString:todayString]) {
            if (dailyCount >= appBannerPerDayValue) {
                return NO;
            }
        }
    }
    return YES;
}

- (void)resetSessionBannerCount {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    [userDefaults setInteger:0 forKey:CLEVERPUSH_APP_BANNER_PER_SESSION_COUNT_KEY];
    [userDefaults synchronize];
}

- (void)incrementSessionBannerCount {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    int sessionCount = (int)[userDefaults integerForKey:CLEVERPUSH_APP_BANNER_PER_SESSION_COUNT_KEY];
    int newCount = sessionCount + 1;
    [userDefaults setInteger:newCount forKey:CLEVERPUSH_APP_BANNER_PER_SESSION_COUNT_KEY];
    [userDefaults synchronize];
}

- (void)incrementDailyBannerCount {
    NSUserDefaults* userDefaults = [NSUserDefaults standardUserDefaults];
    NSString* todayString = [CPUtils getCurrentTimestampWithFormat:@"yyyy-MM-dd"];
    NSString* savedDate = [userDefaults stringForKey:CLEVERPUSH_APP_BANNER_PER_DAY_DATE_KEY];
    int dailyCount = (int)[userDefaults integerForKey:CLEVERPUSH_APP_BANNER_PER_DAY_COUNT_KEY];
    
    if (savedDate && [savedDate isEqualToString:todayString]) {
        [userDefaults setInteger:(dailyCount + 1) forKey:CLEVERPUSH_APP_BANNER_PER_DAY_COUNT_KEY];
    } else {
        [userDefaults setObject:todayString forKey:CLEVERPUSH_APP_BANNER_PER_DAY_DATE_KEY];
        [userDefaults setInteger:1 forKey:CLEVERPUSH_APP_BANNER_PER_DAY_COUNT_KEY];
    }
    [userDefaults synchronize];
}

#pragma mark - Handle app banners with deep link url
+ (void)setBannersForDeepLink:(NSMutableArray *)appBanner {
    bannersForDeepLink = appBanner;
}

+  (NSMutableArray*)getBannersForDeepLink {
    return bannersForDeepLink;
}

+ (void)updateBannersForDeepLinkWithURL:(NSURL*)url {
    NSMutableArray *existingArray = [[CPAppBannerModuleInstance getBannersForDeepLink] mutableCopy];

    if (!existingArray) {
        existingArray = [[NSMutableArray alloc] init];
    }

    NSString *urlString = [NSString stringWithFormat:@"%@", [CPUtils removeQueryParametersFromURL:url]];
    BOOL urlExists = NO;

    for (NSString *existingURL in existingArray) {
        if ([existingURL isEqualToString:urlString]) {
            urlExists = YES;
            break;
        }
    }

    if (!urlExists) {
        if (urlString != nil && ![urlString isKindOfClass:[NSNull class]] && [urlString isKindOfClass:[NSString class]]) {
            [existingArray addObject:urlString];
        }
    }

    [CPAppBannerModuleInstance setBannersForDeepLink:existingArray];
}

#pragma mark - set app banner ids from silent push
+ (void)addSilentPushAppBannersId:(NSString *)appBannerId notificationId:(NSString *)notificationId {
    [self addSilentPushAppBannersId:appBannerId notificationId:notificationId bypassConditions:NO];
}

+ (void)addSilentPushAppBannersId:(NSString *)appBannerId notificationId:(NSString *)notificationId bypassConditions:(BOOL)bypassConditions {
    if ([CPUtils isNullOrEmpty:appBannerId] || [CPUtils isNullOrEmpty:notificationId]) {
        [CPLog debug:@"CPAppBannerModuleInstance: addSilentPushAppBannersId: appBannerId or notification ID is blank, null, or empty."];
        return;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *existingArray = [[defaults objectForKey:CLEVERPUSH_SILENT_PUSH_APP_BANNERS_KEY] mutableCopy];

    if (!existingArray) {
        existingArray = [[NSMutableArray alloc] init];
    }

    NSPredicate *predicate = [NSPredicate predicateWithFormat:@"notificationId == %@", notificationId];
    NSArray *filteredArray = [existingArray filteredArrayUsingPredicate:predicate];

    if (filteredArray != nil && filteredArray.count > 0) {
        NSUInteger index = [existingArray indexOfObject:filteredArray.firstObject];
        if (index != NSNotFound) {
            NSMutableDictionary *existingDict = [filteredArray.firstObject mutableCopy];
            existingDict[@"appBanner"] = appBannerId;
            existingDict[@"bypassConditions"] = @(bypassConditions);
            [existingArray replaceObjectAtIndex:index withObject:existingDict];
        }
    } else {
        if (notificationId != nil && appBannerId != nil) {
            [existingArray addObject:@{
                @"notificationId": notificationId,
                @"appBanner": appBannerId,
                @"bypassConditions": @(bypassConditions)
            }];
        }
    }

    [defaults setObject:existingArray forKey:CLEVERPUSH_SILENT_PUSH_APP_BANNERS_KEY];
    [defaults synchronize];
}

#pragma mark - get app banner ids from silent push
- (void)showPendingSilentPushAppBannersIds:(NSString*)channelId {
    NSMutableArray *appBanners = [[[NSUserDefaults standardUserDefaults] objectForKey:CLEVERPUSH_SILENT_PUSH_APP_BANNERS_KEY] mutableCopy];
    if (appBanners == nil || appBanners.count == 0) {
        return;
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
            return;
        }
        NSMutableArray *objectsToRemove = [[NSMutableArray alloc] init];
        for (NSMutableDictionary *eventsObject in appBanners) {
            BOOL storedBypassConditions = [[eventsObject objectForKey:@"bypassConditions"] boolValue];
            [self showBanner:channelId bannerId:[eventsObject objectForKey:@"appBanner"] notificationId:[eventsObject objectForKey:@"notificationId"] force:storedBypassConditions];
            [objectsToRemove addObject:eventsObject];
        }
        [appBanners removeObjectsInArray:objectsToRemove];
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:CLEVERPUSH_SILENT_PUSH_APP_BANNERS_KEY];
        [[NSUserDefaults standardUserDefaults] synchronize];
    });
}

#pragma mark - Get the value of pageControl from current index
- (void)getCurrentAppBannerPageIndex:(NSNotification *)notification {
    NSDictionary *pagevalue = notification.userInfo;
    if (currentScreenIndex != [pagevalue[@"currentIndex"] integerValue]) {
        currentScreenIndex = [pagevalue[@"currentIndex"] integerValue];
        CPAppBanner *appBanner = pagevalue[@"appBanner"];
        [self sendBannerEvent:@"delivered" forBanner:appBanner forScreen:nil forButtonBlock:nil forImageBlock:nil blockType:nil];
    }
}

#pragma mark - refactor for testcases
- (void)setBanners:(NSMutableArray*)appBanner {
    banners = appBanner;
}

- (NSMutableArray *)getListOfBanners {
    return banners;
}

- (NSMutableArray *)getActiveBanners {
    return activeBanners;
}

- (long)getMinimumSessionLength {
    return [CleverPush isDevelopmentModeEnabled] ? MIN_SESSION_LENGTH_DEV : MIN_SESSION_LENGTH;
}

- (void)setSessions:(long)sessionsCount{
    sessions = sessionsCount;
}

- (BOOL)getPendingBannerRequest {
    return pendingBannerRequest;
}

- (void)setPendingBannerRequest:(BOOL)value {
    pendingBannerRequest = value;
}

- (long)getLastSessionTimestamp {
    return lastSessionTimestamp;
}

- (void)setLastSessionTimestamp:(long)timeStamp {
    lastSessionTimestamp = timeStamp;
}

- (NSMutableArray *)getPendingBannerListeners {
    return pendingBannerListeners;
}

- (void)setPendingBannerListeners:(NSMutableArray*)listeners {
    pendingBannerListeners = listeners;
}

- (void)setActiveBanners:(NSMutableArray*)banners {
    activeBanners = banners;
}

- (void)setPendingBanners:(NSMutableArray*)banners {
    pendingBanners = banners;
}

- (void)setEvents:(NSMutableArray<NSDictionary*>*)event {
    events = event;
}

- (void)setEventsValueForKey:(NSString*)value key:(NSString*)key {
    [events setValue:value forKey:key];
}

- (NSMutableArray<NSDictionary*>*)getEvents {
    if (!events) {
        events = [[NSMutableArray alloc]init];
    }
    return events;
}

- (BOOL)getShowDraftsFlag {
    return showDrafts;
}

- (void)updateShowDraftsFlag:(BOOL)value {
    showDrafts = value;
}

- (void)updateInitialisedFlag:(BOOL)value {
    initialized = value;
}

- (BOOL)isInitialized {
    return initialized;
}

- (void)resetInitialization {
    initialized = NO;
}

-(NSMutableArray *)getPendingBanners {
    return pendingBanners;
}

- (void)setBannersDisabled:(BOOL)value {
    bannersDisabled = value;
}

- (BOOL)getBannersDisabled {
    return bannersDisabled;
}

- (void)setFromNotification:(BOOL)value{
    isFromNotification = value;
}

- (BOOL)isFromNotification{
    return isFromNotification;
}

@end
