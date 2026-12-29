/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#import "LaunchpadMaster.h"
#import <objc/message.h>

@implementation ECSBLayer

+ (void)calculateIconSize:(unsigned long long *)iconSize
             miniIconSize:(unsigned long long *)miniIconSize
                forBounds:(CGRect)bounds
           andScaleFactor:(float)scaleFactor
          usingLeftMargin:(double)leftMargin
              rightMargin:(double)rightMargin
                topMargin:(double)topMargin
             bottomMargin:(double)bottomMargin
                zoomStyle:(long long)zoomStyle
               zoomFactor:(double)zoomFactor
         withNumberOfRows:(unsigned long long)rows
               andColumns:(unsigned long long)columns {
    double dx = bounds.size.width * 0.2 * zoomFactor;
    double adjRight = floor(rightMargin + dx);
    double adjLeft = floor(leftMargin + dx);

    double top = topMargin;
    if (((NSUInteger)zoomStyle & ~2ULL) != 0) {
        top += bounds.size.height * 0.2 * zoomFactor;
    }
    double adjTop = floor(top);

    double availHeight = bounds.size.height - 30.0;
    double bottom = bottomMargin;
    if ((NSUInteger)(zoomStyle - 1) < 2) {
        bottom += availHeight * 0.2 * zoomFactor;
    }
    double adjBottom = floor(bottom) - 15.0;

    CGRect gridBounds = CGRectMake(0.0,
                                   0.0,
                                   bounds.size.width - (adjLeft + adjRight),
                                   availHeight - (adjTop + adjBottom));
    [ECSBGridLayer calculateIconSize:iconSize
                        miniIconSize:miniIconSize
                           forBounds:gridBounds
                      andScaleFactor:scaleFactor
                    withNumberOfRows:rows
                          andColumns:columns];
}

- (id)initWithPager:(id)pager scaleFactor:(float)scaleFactor layoutRTL:(BOOL)layoutRTL {
    self = [super initWithPager:pager layoutRTL:layoutRTL];
    if (self) {
        [self setMasksToBounds:NO];
        _searchString = @"";
        [_scrollLayer setMasksToBounds:NO];
        _zoomFactor = 0.5;
        _zoomStyle = 0;
        _scaleFactor = scaleFactor;

        _noResultsContainerLayer = [CALayer new];
        if ([_noResultsContainerLayer respondsToSelector:@selector(setAllowsGroupBlending:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(_noResultsContainerLayer, @selector(setAllowsGroupBlending:), NO);
        }
        [self insertSublayer:_noResultsContainerLayer atIndex:0];

        _noResultsLayer = [ECShadowTextLayer new];
        NSString *noResultsStr = [[NSBundle mainBundle] localizedStringForKey:@"No Results" value:@"" table:nil];
        [_noResultsLayer setString:noResultsStr];
        [_noResultsLayer setOpacity:0.0f];
        [_noResultsLayer setAlignmentMode:kCAAlignmentCenter];
        CTFontRef noResFont = CTFontCreateUIFontForLanguage((CTFontUIFontType)0x67, 40.0, NULL);
        [_noResultsLayer setFont:(void *)noResFont];
        if (noResFont) CFRelease(noResFont);
        [_noResultsLayer setFontSize:40.0];
        CGColorRef fgColor = CGColorCreateGenericGray(0.20392156862745098, 1.0);
        [_noResultsLayer setForegroundColor:fgColor];
        CGColorRelease(fgColor);
        [_noResultsLayer setCompositingFilter:kCAFilterPlusL];
        CGColorRef shadowColor = CGColorCreateGenericGray(0.0, 0.2);
        [_noResultsLayer setTextShadowColor:(__bridge id)shadowColor];
        CGColorRelease(shadowColor);
        [_noResultsLayer setTextShadowOffset:CGSizeMake(0.0, -1.0)];
        [_noResultsLayer setTextShadowBlur:2.0];
        [_noResultsLayer setContentsScale:(double)_scaleFactor];
        [_noResultsContainerLayer addSublayer:_noResultsLayer];

        _searchTextInputLayer = [[ECTextInputLayer alloc] initWithCGSize:CGSizeMake(250.0, 25.0)
                                                                    type:1
                                                             scaleFactor:_scaleFactor
                                                               layoutRTL:layoutRTL
                                                         containerWindow:nil];
        [_searchTextInputLayer setFadeWhenNotActive:YES];
        CTFontRef searchFont = CTFontCreateUIFontForLanguage((CTFontUIFontType)0x67, 16.0, NULL);
        [_searchTextInputLayer setFont:(__bridge id)searchFont];
        if (searchFont) CFRelease(searchFont);
        [_searchTextInputLayer setFontSize:16.0];
        NSString *searchStr = [[NSBundle mainBundle] localizedStringForKey:@"Search" value:@"" table:nil];
        [_searchTextInputLayer setPlaceholderString:searchStr];
        CGColorRef white = CGColorCreateGenericGray(1.0, 1.0);
        [_searchTextInputLayer setForegroundColor:white];
        CGColorRelease(white);
        [_searchTextInputLayer setEventDelegate:self];
        [_searchTextInputLayer addObserver:self forKeyPath:@"stringValue" options:0 context:NULL];
        [self addSublayer:_searchTextInputLayer];

        _numberOfColumnsPerPage = 7;
        _numberOfRowsPerPage = 5;
    }
    return self;
}

- (void)dealloc {
    if (_noResultsLayer) {
        [_noResultsLayer removeFromSuperlayer];
    }
    if (_noResultsContainerLayer) {
        [_noResultsContainerLayer removeFromSuperlayer];
    }
    if (_searchTextInputLayer) {
        [_searchTextInputLayer removeObserver:self forKeyPath:@"stringValue"];
        [_searchTextInputLayer removeFromSuperlayer];
    }
    if (_searchStringTimer) {
        dispatch_source_cancel(_searchStringTimer);
    }
    if (_pageChangeTimer) {
        dispatch_source_cancel(_pageChangeTimer);
    }
}

- (void)setSearchString:(id)searchString {
    if (_searchString == searchString && [_searchString isEqualToString:searchString]) {
        return;
    }
    _searchString = searchString;
    _searchStringBeingSet = YES;
    [_searchTextInputLayer setStringValue:searchString];
    _searchStringBeingSet = NO;
}

- (void)setScrollValue:(double)scrollValue {
    ECPager *pager = _pager;
    if (![pager disableScrolling]) {
        NSUInteger pageCount = [[pager pages] count];
        CGRect bounds = [self bounds];
        double targetX;
        if (scrollValue >= 0.0) {
            double maxX = (double)(pageCount - 1) * bounds.size.width;
            targetX = scrollValue;
            if (scrollValue > maxX) {
                targetX = (scrollValue - maxX) * 0.25 + maxX;
            }
        } else {
            targetX = scrollValue * 0.25;
        }
        [_scrollLayer scrollToPoint:CGPointMake(targetX, 0.0)];
    }
}

- (void)setZoomFactor:(double)zoomFactor {
    if (_zoomFactor != zoomFactor) {
        double clamped = zoomFactor <= 1.0 ? zoomFactor : 1.0;
        _zoomFactor = zoomFactor < 0.0 ? 0.0 : clamped;
    }
}

- (double)adjustedLeftMargin {
    CGRect bounds = [self bounds];
    return floor(bounds.size.width * 0.2 * _zoomFactor + _leftMargin);
}

- (double)adjustedRightMargin {
    CGRect bounds = [self bounds];
    return floor(bounds.size.width * 0.2 * _zoomFactor + _rightMargin);
}

- (double)adjustedTopMargin {
    CGRect bounds = [self bounds];
    double top = _topMargin;
    if (((NSUInteger)_zoomStyle & ~2ULL) != 0) {
        top += bounds.size.height * 0.2 * _zoomFactor;
    }
    return floor(top);
}

- (double)adjustedBottomMargin {
    CGRect bounds = [self bounds];
    double bottom = _bottomMargin;
    if ((NSUInteger)(_zoomStyle - 1) < 2) {
        bottom += (bounds.size.height - 30.0) * 0.2 * _zoomFactor;
    }
    return floor(bottom);
}

- (void)setScaleFactor:(float)scaleFactor {
    if (_scaleFactor == scaleFactor) {
        return;
    }
    _scaleFactor = scaleFactor;
    [_searchTextInputLayer setScaleFactor:scaleFactor];
    [_noResultsLayer setContentsScale:(double)scaleFactor];
}

- (void)setCurrentPageIndex:(unsigned long long)pageIndex {
    ECPager *pager = _pager;
    if (pager && ![pager disableScrolling]) {
        NSArray *pages = [pager pages];
        NSUInteger count = [pages count];
        if (pageIndex < count) {
            [super setCurrentPageIndex:pageIndex];
            ECSBPage *page = pages[pageIndex];
            if (page) {
                [page setRecentlyViewed:YES];
            }
        } else if (count == 0 && pageIndex == 0) {
            [super setCurrentPageIndex:0];
        }
    }
}

- (void)observeValueForKeyPath:(id)keyPath ofObject:(id)object change:(id)change context:(void *)context {
    if (object == _searchTextInputLayer && [keyPath isEqualToString:@"stringValue"]) {
        if (!_searchStringBeingSet) {
            NSString *val = [_searchTextInputLayer stringValue];
            void (^applySearch)(void) = ^{
                NSString *curVal = [_searchTextInputLayer stringValue];
                if (![_searchString isEqualToString:curVal]) {
                    _searchString = curVal;
                    ECSBPager *pager = (ECSBPager *)_pager;
                    id handler = [pager handler];
                    if ([curVal length] == 0) {
                        if ([handler respondsToSelector:@selector(searchTextCleared)]) {
                            [handler searchTextCleared];
                        }
                    } else {
                        if ([handler respondsToSelector:@selector(searchTextChanged:)]) {
                            [handler searchTextChanged:_searchString];
                        }
                    }
                }
                if (_searchStringTimer) {
                    dispatch_source_cancel(_searchStringTimer);
                }
                _searchStringTimer = nil;
            };

            if ([val length] == 0) {
                applySearch();
            } else {
                if (_searchStringTimer) {
                    dispatch_source_cancel(_searchStringTimer);
                }
                _searchStringTimer = nil;
                dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_event_handler(timer, ^{
                    applySearch();
                });
                dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 150000000LL), 150000000ULL, 0);
                dispatch_resume(timer);
                _searchStringTimer = timer;
            }
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (BOOL)keyDown:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    NSString *searchStr = _searchString ?: @"";
    unsigned short keyData = (unsigned short)[event keyData];
    _keyDownHandled = NO;

    if ([_searchTextInputLayer isMarked]) {
        [_searchTextInputLayer handleKeyEvent:event];
        _keyDownHandled = YES;
        return YES;
    }

    if (keyData == 9) {
        [_searchTextInputLayer setHasFocus:![_searchTextInputLayer hasFocus]];
        _keyDownHandled = YES;
        return NO;
    }

    if ([event commandKeyDown] && (keyData == 0xf702 || keyData == 0xf703)) {
        _keyDownHandled = YES;
        return NO;
    }

    if (keyData == 0x20) {
        if ([[ECModalEventController sharedController] coreDragging]) {
            ECSBItem *draggedOver = [pager draggedOverItem];
            if ([draggedOver isKindOfClass:[ECSBGroupItem class]]) {
                NSArray *pages = [pager pages];
                NSUInteger curIdx = [self currentPageIndex];
                ECSBPage *page = (curIdx < [pages count]) ? pages[curIdx] : nil;
                [page cancelTimers];
                ECSBGroupItemLayer *groupLayer = (ECSBGroupItemLayer *)[draggedOver itemLayer];
                if (![pager closingGroup] && ![pager openingGroup]) {
                    if (![groupLayer groupShown]) {
                        [pager showGroupForItemLayer:groupLayer onPage:page];
                    } else {
                        [pager hideGroup];
                    }
                }
            } else {
                [[pager handler] performActionForItem:[draggedOver clientItem] withEvent:event sender:self];
            }
            _keyDownHandled = YES;
            [gDockGlobals setSpringboardHackToIgnoreNextKeyUp:YES];
            return NO;
        }
    } else if (keyData == 0xf703) {
        _keyDownHandled = YES;
        if ([searchStr length] != 0 && [_searchTextInputLayer hasFocus]) {
            [_searchTextInputLayer handleKeyEvent:event];
            return YES;
        }
        return NO;
    } else {
        _keyDownHandled = YES;
        if (keyData == 3 || keyData == 13 || keyData == 27 || keyData == 0xf700 || keyData == 0xf701) {
            return NO;
        }
        if (keyData == 0xf702) {
            if ([_searchTextInputLayer hasFocus]) {
                [_searchTextInputLayer handleKeyEvent:event];
                return YES;
            }
            return NO;
        }
    }

    _keyDownHandled = NO;
    if ([[pager eventHandler] dragCapture] == nil) {
        if (![_searchTextInputLayer textFieldActive]) {
            [_searchTextInputLayer setTextFieldActive:YES];
        }
        return [_searchTextInputLayer handleKeyEvent:event];
    }
    [_searchTextInputLayer setTextFieldActive:NO];
    [_searchTextInputLayer setHasFocus:NO];
    return NO;
}

- (BOOL)keyUp:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([[pager eventHandler] dragCapture] != nil) {
        [_searchTextInputLayer setTextFieldActive:NO];
        [_searchTextInputLayer setHasFocus:NO];
        return NO;
    }
    if (!_keyDownHandled) {
        if (![_searchTextInputLayer textFieldActive]) {
            [_searchTextInputLayer setTextFieldActive:YES];
        }
        return [_searchTextInputLayer handleKeyEvent:event];
    }
    return NO;
}

- (void)cancelTimers {
    if (_searchStringTimer) {
        dispatch_source_cancel(_searchStringTimer);
    }
    _searchStringTimer = nil;
    if (_pageChangeTimer) {
        dispatch_source_cancel(_pageChangeTimer);
    }
    _pageChangeTimer = nil;
}

- (void)layout {
    ECSBPager *pager = (ECSBPager *)_pager;
    id pagerSource = [pager pagerSource];
    NSMutableArray *pages = [pager pages];
    NSArray *pageItems = [pagerSource pageItemsForPager:pager];
    BOOL rtl = [self layoutRTL];
    NSInteger existingCount = (NSInteger)[pages count];
    NSUInteger pageCount = [pagerSource numberOfPagesForPager:pager];

    double notchHeight = 0.0;
    id display = (gDockBar && [gDockBar respondsToSelector:@selector(display)])
        ? ((id (*)(id, SEL))objc_msgSend)(gDockBar, @selector(display))
        : nil;
    if (display && [display respondsToSelector:@selector(notchBounds)]) {
        CGRect notchBounds = [(LPStandaloneDisplay *)display notchBounds];
        notchHeight = notchBounds.size.height;
    }

    double leftMargin = [self adjustedLeftMargin];
    double rightMargin = [self adjustedRightMargin];
    double topMargin = [self adjustedTopMargin] + notchHeight;
    double bottomMargin = [self adjustedBottomMargin];

    if (_pagerControlVisibility == 1 || (_pagerControlVisibility == 3 && pageCount == 1)) {
        bottomMargin -= 15.0;
    }

    if (existingCount < (NSInteger)pageCount) {
        NSUInteger idx = 0;
        for (ECSBPageItem *pageItem in pageItems) {
            if ([pageItem page] == nil) {
                ECSBPage *page = [pagerSource makePageForPager:pager atIndex:idx];
                if (page && [page layer]) {
                    [pages insertObject:page atIndex:idx];
                    [_scrollLayer addSublayer:[page layer]];
                }
            }
            idx++;
        }
    } else if (existingCount > (NSInteger)pageCount) {
        NSMutableSet *validPages = [[NSMutableSet alloc] initWithCapacity:0];
        for (ECSBPageItem *pageItem in pageItems) {
            ECSBPage *p = [pageItem page];
            if (p) {
                [validPages addObject:p];
            }
        }
        for (NSInteger i = existingCount - 1; i >= (NSInteger)pageCount; i--) {
            ECSBPage *page = pages[(NSUInteger)i];
            if (page && ![validPages containsObject:page]) {
                [[page layer] removeFromSuperlayer];
                [pages removeObjectAtIndex:(NSUInteger)i];
            }
        }
    }

    CGRect bounds = [self bounds];
    double availHeight = bounds.size.height - 30.0;
    [_scrollLayer setFrame:CGRectMake(bounds.origin.x, bottomMargin, bounds.size.width, availHeight - bottomMargin)];

    double pageWidth = bounds.size.width - (leftMargin + rightMargin);
    double pageHeight = availHeight - (bottomMargin + topMargin);
    double pageX = rtl ? ((double)pageCount * bounds.size.width - (rightMargin + pageWidth)) : leftMargin;

    if (CGRectEqualToRect(bounds, CGRectZero) || (bounds.size.width > 1.0 && bounds.size.height > 1.0)) {
        double pageStep = rtl ? -bounds.size.width : bounds.size.width;
        for (ECSBPage *page in pages) {
            [[page layer] setFrame:CGRectMake(pageX, 0.0, pageWidth, pageHeight)];
            [pagerSource layoutPage:page forPager:pager];
            pageX += pageStep;
        }

        NSUInteger scrollIdx = rtl ? (pageCount - 1 - _currentPageIndex) : _currentPageIndex;
        [_scrollLayer scrollToPoint:CGPointMake((double)scrollIdx * bounds.size.width, 0.0)];

        CGRect contentRect = CGRectMake(leftMargin, bottomMargin, pageWidth, pageHeight);
        CGSize prefSize = [_noResultsLayer preferredFrameSize];
        double nrW = prefSize.width + 10.0;
        double nrH = prefSize.height + 10.0;
        [_noResultsContainerLayer setFrame:CGRectMake(floor(CGRectGetMidX(contentRect) - nrW * 0.5),
                                                      floor(CGRectGetMidY(contentRect) - nrH * 0.5),
                                                      nrW,
                                                      nrH)];
        [_noResultsLayer setFrame:[_noResultsContainerLayer bounds]];

        double searchX = CGRectGetMidX(bounds) - 125.0;
        double searchY = CGRectGetMaxY(bounds) - (topMargin + 25.0 - 10.0);

        BOOL disable = ECDisableActionsBegin();
        BOOL hideControl = YES;
        if (_pagerControlVisibility != 1 && !((_pagerControlVisibility == 2 || _pagerControlVisibility == 3) && pageCount == 1)) {
            hideControl = [pager groupShown];
        }
        [_controlLayer setHidden:hideControl];

        double ctrlY = floor(_bottomMargin * 0.5 - 7.5);
        if (ctrlY < 0.0) {
            ctrlY = 0.0;
        }
        [_controlLayer setFrame:CGRectMake(0.0, ctrlY, bounds.size.width, 15.0)];
        [_controlLayer layout];
        [_searchTextInputLayer setFrame:CGRectMake(searchX, searchY, 250.0, 25.0)];
        ECDisableActionsEnd(disable);
    } else {
        os_log_error(OS_LOG_DEFAULT, "Layer bounds is too small to layout correctly (%f, %f) - (%f, %f).",
                     bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height);
    }
}

- (BOOL)leftMouseDown:(id)event {
    _mouseDragged = NO;
    _leftMouseDown = YES;
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown]) {
        return YES;
    }
    return [super leftMouseDown:event];
}

- (BOOL)leftMouseDragged:(id)event {
    if (!_mouseDragged) {
        CGPoint loc = [(ECEvent *)event location];
        if (fabs(_startLocation.x - loc.x) >= 3.0 || fabs(_startLocation.y - loc.y) >= 3.0) {
            _mouseDragged = YES;
        }
    }
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown]) {
        return YES;
    }
    return [super leftMouseDragged:event];
}

- (BOOL)leftMouseUp:(id)event {
    BOOL wasDown = _leftMouseDown;
    _leftMouseDown = NO;
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown]) {
        [pager setGroupShown:NO];
        return YES;
    }
    BOOL res = [super leftMouseUp:event];
    if (wasDown && !_mouseDragged) {
        if (![pager closingGroup] && ![pager openingGroup] && ![pager removingGroup] && ![pager makingGroup]) {
            id gridActionHandler = [pager gridActionHandler];
            if ([gridActionHandler respondsToSelector:@selector(cancelGridActionWithEvent:sender:)]) {
                [gridActionHandler cancelGridActionWithEvent:event sender:self];
            }
        }
    }
    _mouseDragged = NO;
    return res;
}

- (BOOL)gesture:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown] || ![pager canScroll]) {
        return YES;
    }
    BOOL rtl = [self layoutRTL];
    long long gestureType = [event gestureType];
    if (gestureType == 6) {
        if ([[pager eventHandler] dragCapture] != nil) {
            return YES;
        }
        unsigned long long phase = [event gesturePhase];
        if (phase & 1) {
            if (_scrollWheelTimer) {
                dispatch_source_cancel(_scrollWheelTimer);
            }
            _scrollWheelTimer = nil;
            _isGestureScrolling = YES;
            _startScrollValue = [self scrollValue];
            _startLocation = [(ECEvent *)event location];
            _lastLocation = _startLocation;
            _lastTime = [event time];
            _cummulativeDelta = 0.0;
        } else if (phase & 4) {
            _isGestureScrolling = NO;
            if (_scrollWheelTimer) {
                dispatch_source_cancel(_scrollWheelTimer);
            }
            _scrollWheelTimer = nil;
            double curScroll = [self scrollValue];
            double diff = curScroll - _startScrollValue;
            unsigned long long dt = [event time] - _lastTime;
            if ((fabs(diff) / (double)dt) * 10000000.0 <= 2.0) {
                [self scrollToPageIndex:[self currentPageIndex]];
            } else {
                NSUInteger pageCount = [[pager pages] count];
                if (pageCount != 0) {
                    if (curScroll < 0.0) {
                        [self setCurrentPageIndex:rtl ? (pageCount - 1) : 0];
                    } else {
                        NSUInteger curIdx = [self currentPageIndex];
                        NSUInteger targetIdx;
                        if (!rtl) {
                            NSUInteger nextIdx = (curIdx + ((_startScrollValue < curScroll) ? 2 : 0)) - 1;
                            targetIdx = (nextIdx < pageCount) ? nextIdx : (pageCount - 1);
                        } else {
                            NSInteger nextIdx = (NSInteger)(curIdx + ((curScroll <= _startScrollValue) ? 2 : 0)) - 1;
                            targetIdx = (nextIdx > 0) ? (NSUInteger)nextIdx : 0;
                        }
                        [self setCurrentPageIndex:targetIdx];
                    }
                }
            }
        }
    } else if (gestureType == 16) {
        long long navType = [event navigationGestureType];
        NSUInteger curIdx = [self currentPageIndex];
        switch (navType) {
            case 0:
            case 2:
                [self setCurrentPageIndex:rtl ? (curIdx + 1) : (curIdx - 1)];
                break;
            case 1:
            case 3:
                [self setCurrentPageIndex:rtl ? (curIdx - 1) : (curIdx + 1)];
                break;
            default:
                break;
        }
    }
    return YES;
}

- (BOOL)scrollWheel:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown] || ![pager canScroll]) {
        return YES;
    }

    // Trackpad / Magic Mouse continuous scroll delivers scrollWheelPhase (1=Began, 2=Changed, 4=Ended, 8=Cancelled, 0x10=MayBegin)
    // directly on kCGEventScrollWheel in standalone AppKit windows (without a separate CGEventType 29 gestureType==6 wrapper).
    // Drive _isGestureScrolling directly from scrollWheelPhase so two-finger page swiping tracks 1:1 with zero 75ms timer stutter
    // and settles immediately on finger lift with velocity-based easing, matching real Launchpad.
    unsigned long long phase = [event scrollWheelPhase];
    BOOL rtl = [self layoutRTL];

    if (phase == 0x10 /* MayBegin */) {
        return YES;
    }

    if (phase == 4 /* Ended */ || phase == 8 /* Cancelled */) {
        if (_scrollWheelTimer) {
            dispatch_source_cancel(_scrollWheelTimer);
            _scrollWheelTimer = nil;
        }
        if (_isGestureScrolling) {
            _isGestureScrolling = NO;
            double curScroll = [self scrollValue];
            double diff = curScroll - _startScrollValue;
            unsigned long long nowTime = [event time];
            unsigned long long dt = (nowTime > _lastTime) ? (nowTime - _lastTime) : 0;
            double velocity = (dt > 0) ? ((fabs(diff) / (double)dt) * 10000000.0) : 0.0;
            double width = [self bounds].size.width;
            BOOL enoughMove = (phase != 8) && (velocity > 2.0 || (width > 1.0 && fabs(diff) >= width * 0.35));
            if (!enoughMove || fabs(diff) < 1.0) {
                [self scrollToPageIndex:[self currentPageIndex]];
            } else {
                NSUInteger pageCount = [[pager pages] count];
                if (pageCount != 0) {
                    if (curScroll < 0.0) {
                        [self setCurrentPageIndex:rtl ? (pageCount - 1) : 0];
                    } else {
                        NSUInteger curIdx = [self currentPageIndex];
                        NSUInteger targetIdx;
                        if (!rtl) {
                            NSInteger nextIdx = (NSInteger)curIdx + ((_startScrollValue < curScroll) ? 1 : -1);
                            if (nextIdx < 0) nextIdx = 0;
                            targetIdx = ((NSUInteger)nextIdx < pageCount) ? (NSUInteger)nextIdx : (pageCount - 1);
                        } else {
                            NSInteger nextIdx = (NSInteger)curIdx + ((curScroll <= _startScrollValue) ? 1 : -1);
                            if (nextIdx < 0) nextIdx = 0;
                            targetIdx = ((NSUInteger)nextIdx < pageCount) ? (NSUInteger)nextIdx : (pageCount - 1);
                        }
                        [self setCurrentPageIndex:targetIdx];
                    }
                }
            }
        }
        return YES;
    }

    if ([event isMomentum]) {
        return YES;
    }

    if (phase == 1 /* Began */ || (phase == 2 /* Changed */ && !_isGestureScrolling)) {
        if (_scrollWheelTimer) {
            dispatch_source_cancel(_scrollWheelTimer);
            _scrollWheelTimer = nil;
        }
        if ([[_scrollLayer animationKeys] count] > 0) {
            CALayer *pres = [_scrollLayer presentationLayer];
            double presX = pres ? pres.bounds.origin.x : [self scrollValue];
            BOOL disable = ECDisableActionsBegin();
            [_scrollLayer removeAllAnimations];
            [_scrollLayer scrollToPoint:CGPointMake(presX, 0.0)];
            ECDisableActionsEnd(disable);
        }
        _isGestureScrolling = YES;
        _startScrollValue = [self scrollValue];
        _startLocation = [(ECEvent *)event location];
        _lastLocation = _startLocation;
        _lastTime = [event time];
        _cummulativeDelta = 0.0;
    }

    double dx = [event deltaX];
    double dy = [event deltaY];
    double absX = fabs(dx);
    double absY = fabs(dy);
    double primary = (absY < absX) ? (dx * 2.0) : (dy * 2.0);
    double secondary = (absY < absX) ? (dy * 2.0) : (dx * 2.0);
    if (primary != 0.0 || secondary != 0.0) {
        if (!_isGestureScrolling) {
            if (!_scrollWheelTimer) {
                _startScrollValue = [self scrollValue];
                _startLocation = [(ECEvent *)event location];
                _lastLocation = _startLocation;
                _lastTime = [event time];
                _cummulativeDelta = 0.0;
            }
            BOOL disable = ECDisableActionsBegin();
            double delta = gSpringboardReverseScrollGesture ? -primary : primary;
            _cummulativeDelta += delta;
            [self setScrollValue:_startScrollValue + _cummulativeDelta];
            ECDisableActionsEnd(disable);

            if (_scrollWheelTimer) {
                dispatch_source_cancel(_scrollWheelTimer);
            }
            _scrollWheelTimer = nil;

            BOOL slow = [ECModalEventController shiftKeyDown];
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(timer, ^{
                if (_scrollWheelTimer) {
                    dispatch_source_cancel(_scrollWheelTimer);
                }
                _scrollWheelTimer = nil;
                double curScroll = [self scrollValue];
                ECPager *p = _pager;
                NSUInteger pageCount = [[p pages] count];
                if (pageCount != 0) {
                    if (curScroll < 0.0) {
                        [self setCurrentPageIndex:rtl ? (pageCount - 1) : 0];
                    } else if (curScroll > 0.0) {
                        NSUInteger curIdx = [self currentPageIndex];
                        NSUInteger targetIdx;
                        if (rtl) {
                            NSInteger nextIdx = (NSInteger)(curIdx + ((curScroll <= _startScrollValue) ? 2 : 0)) - 1;
                            targetIdx = (nextIdx > 0) ? (NSUInteger)nextIdx : 0;
                        } else {
                            NSUInteger nextIdx = (curIdx + ((_startScrollValue < curScroll) ? 2 : 0)) - 1;
                            targetIdx = (nextIdx < pageCount) ? nextIdx : (pageCount - 1);
                        }
                        [self setCurrentPageIndex:targetIdx];
                    }
                }
            });
            int64_t delay = slow ? 375000000LL : 75000000LL;
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, delay), DISPATCH_TIME_FOREVER, 0);
            dispatch_resume(timer);
            _scrollWheelTimer = timer;
        } else {
            BOOL disable = ECDisableActionsBegin();
            double delta = gSpringboardReverseScrollGesture ? -primary : primary;
            _cummulativeDelta += delta;
            [self setScrollValue:_startScrollValue + _cummulativeDelta];
            ECDisableActionsEnd(disable);
        }
    }
    return YES;
}

- (BOOL)leftMouseDown:(id)event in:(id)layer {
    if (layer == _searchTextInputLayer) {
        BOOL wasActive = [_searchTextInputLayer textFieldActive];
        if (!wasActive) {
            [_searchTextInputLayer setTextFieldActive:YES];
        }
        [_searchTextInputLayer setHasFocus:YES];
        return !wasActive;
    }
    return NO;
}

- (BOOL)leftMouseUp:(id)event in:(id)layer {
    return NO;
}

- (BOOL)dragEntered:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    if ([pager groupShown]) {
        return NO;
    }

    CGPoint globalLoc = [(ECEvent *)event location];
    CALayer *superlayer = [self superlayer];
    id hitWindow = [event hitWindow];
    CGPoint winPt = [hitWindow convertPointFromGlobal:globalLoc];
    CGPoint pt = [superlayer convertPoint:winPt fromLayer:nil];

    CGRect insetBounds = CGRectInset([self bounds], 50.0, 0.0);
    double minX = CGRectGetMinX(insetBounds);
    double maxX = CGRectGetMaxX(insetBounds);

    NSUInteger targetPage = [pager currentPageIndex];
    BOOL goLeft = NO;
    BOOL goRight = NO;

    if (pt.x < minX) {
        goLeft = YES;
        if (targetPage > 0) {
            targetPage -= 1;
        }
    } else if (pt.x > maxX) {
        goRight = YES;
        NSUInteger pageCount = [[pager pages] count];
        if (pageCount > 0 && targetPage < pageCount - 1) {
            targetPage += 1;
        }
    } else {
        if (_pageChangeTimer) {
            dispatch_source_cancel(_pageChangeTimer);
        }
        _pageChangeTimer = nil;
        return NO;
    }

    if (targetPage == [pager currentPageIndex]) {
        if (_pageChangeTimer) {
            dispatch_source_cancel(_pageChangeTimer);
        }
        _pageChangeTimer = nil;
    } else {
        if (_pageChangeTimer) {
            dispatch_source_cancel(_pageChangeTimer);
        }
        _pageChangeTimer = nil;
        BOOL slow = [ECModalEventController shiftKeyDown];
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(timer, ^{
            if (_pageChangeTimer) {
                dispatch_source_cancel(_pageChangeTimer);
            }
            _pageChangeTimer = nil;
            [pager setCurrentPageIndex:targetPage];

            BOOL slowRepeat = [ECModalEventController shiftKeyDown];
            uint64_t interval = slowRepeat ? 3750000000ULL : 750000000ULL;
            int64_t delta = slowRepeat ? 3750000000LL : 750000000LL;
            dispatch_source_t repeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(repeatTimer, ^{
                NSUInteger cur = [pager currentPageIndex];
                NSUInteger next = cur;
                if (goLeft && cur > 0) {
                    next = cur - 1;
                } else if (goRight) {
                    NSUInteger cnt = [[pager pages] count];
                    if (cur < cnt - 1) {
                        next = cur + 1;
                    }
                }
                if (next != cur) {
                    [pager setCurrentPageIndex:next];
                }
            });
            dispatch_source_set_timer(repeatTimer, dispatch_time(DISPATCH_TIME_NOW, delta), interval, 0);
            dispatch_resume(repeatTimer);
            _pageChangeTimer = repeatTimer;
        });
        int64_t initialDelay = slow ? 3500000000LL : 700000000LL;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, initialDelay), DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(timer);
        _pageChangeTimer = timer;
    }

    return NO;
}

- (BOOL)dragExited:(id)event {
    return NO;
}

- (id)searchString {
    return _searchString;
}

- (id)searchTextInputLayer {
    return _searchTextInputLayer;
}

- (id)noResultsLayer {
    return _noResultsLayer;
}

- (double)zoomFactor {
    return _zoomFactor;
}

- (long long)zoomStyle {
    return _zoomStyle;
}

- (void)setZoomStyle:(long long)zoomStyle {
    _zoomStyle = zoomStyle;
}

- (float)scaleFactor {
    return _scaleFactor;
}

- (unsigned long long)numberOfRowsPerPage {
    return _numberOfRowsPerPage;
}

- (void)setNumberOfRowsPerPage:(unsigned long long)rows {
    _numberOfRowsPerPage = rows;
}

- (unsigned long long)numberOfColumnsPerPage {
    return _numberOfColumnsPerPage;
}

- (void)setNumberOfColumnsPerPage:(unsigned long long)columns {
    _numberOfColumnsPerPage = columns;
}

@end
