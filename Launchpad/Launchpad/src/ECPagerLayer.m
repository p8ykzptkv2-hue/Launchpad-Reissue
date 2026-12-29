/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#import "LaunchpadMaster.h"

static float sSpringboardPageDuration = -1.0f;

@implementation ECPagerLayer

- (id)initWithPager:(id)pager layoutRTL:(BOOL)layoutRTL {
    self = [super init];
    if (self) {
        self.masksToBounds = YES;
        _pager = pager;
        _layoutRTL = layoutRTL;

        _scrollLayer = [CAScrollLayer new];
        _scrollLayer.scrollMode = kCAScrollHorizontally;

        _controlLayer = [[ECPagerControlLayer alloc] initWithPager:pager layoutRTL:layoutRTL];
        self.sublayers = @[ _scrollLayer, _controlLayer ];

        _leftMargin = 10.0;
        _rightMargin = 10.0;
        _topMargin = 10.0;
        _bottomMargin = 10.0;
        _currentPageIndex = 0;
        _isGestureScrolling = 0;
        _pagerControlVisibility = 2;

        if (gEyeCandyShowBorders) {
            self.borderWidth = 1.0;
            CGColorRef blue = CGColorCreateGenericRGB(0.0, 0.0, 1.0, 1.0);
            self.borderColor = blue;
            CGColorRelease(blue);
        }
    }
    return self;
}

- (void)dealloc {
    if (_scrollWheelTimer) {
        dispatch_source_cancel(_scrollWheelTimer);
    }
}

- (double)scrollValue {
    if (_scrollLayer) {
        return _scrollLayer.bounds.origin.x;
    }
    return 0.0;
}

- (void)setScrollValue:(double)value {
    if ([_pager disableScrolling]) {
        return;
    }
    unsigned long long pageCount = [[_pager pages] count];
    CGRect bounds = self.bounds;
    double targetX;
    if (value >= 0.0) {
        double maxScroll = (pageCount > 0) ? (double)(pageCount - 1) * bounds.size.width : 0.0;
        if (value > maxScroll) {
            targetX = (value - maxScroll) * 0.25 + maxScroll;
        } else {
            targetX = value;
        }
    } else {
        targetX = value * 0.25;
    }
    [_scrollLayer scrollToPoint:CGPointMake(targetX, 0.0)];
}

- (void)setCurrentPageIndex:(unsigned long long)index {
    if ([_pager disableScrolling]) {
        return;
    }
    unsigned long long pageCount = [[_pager pages] count];
    if (index < pageCount) {
        if (_currentPageIndex == index) {
            [self scrollToPageIndex:index];
            return;
        }
        [_pager willChangeToPageIndex:index];
        _currentPageIndex = index;
        [self scrollToPageIndex:index];
        [_pager didChangeToPageIndex:index];
    } else if (index == 0) {
        _currentPageIndex = 0;
    }
}

- (void)setLayoutRTL:(BOOL)layoutRTL {
    if (_layoutRTL == layoutRTL) {
        return;
    }
    _layoutRTL = layoutRTL;
    [_controlLayer setLayoutRTL:layoutRTL];
    [self layout];
}

- (void)layout {
    id source = [_pager pagerSource];
    NSMutableArray *pages = [_pager pages];
    unsigned long long existingCount = [pages count];
    unsigned long long numPages = [source numberOfPagesForPager:_pager];

    double effectiveBottom = _bottomMargin;
    if (_pagerControlVisibility == 1 || (_pagerControlVisibility == 3 && numPages == 1)) {
        effectiveBottom = _bottomMargin - 15.0;
    }

    if ((long long)existingCount < (long long)numPages) {
        for (unsigned long long i = existingCount; i < numPages; i++) {
            ECPage *page = [source makePageForPager:_pager atIndex:i];
            CALayer *pageLayer = [page layer];
            if (pageLayer) {
                [pages addObject:page];
                [_scrollLayer addSublayer:pageLayer];
            }
        }
    } else if ((long long)numPages < (long long)existingCount) {
        unsigned long long i = existingCount;
        while ((long long)numPages < (long long)i) {
            i--;
            ECPage *page = pages[i];
            if (page) {
                [[page layer] removeFromSuperlayer];
                [pages removeObjectAtIndex:i];
            }
        }
    }

    BOOL rtl = _layoutRTL;
    CGRect bounds = self.bounds;
    [_scrollLayer setFrame:CGRectMake(bounds.origin.x, effectiveBottom, bounds.size.width, bounds.size.height - effectiveBottom)];

    double pageWidth = bounds.size.width - (_rightMargin + _leftMargin);
    double pageHeight = bounds.size.height - (_topMargin + effectiveBottom);
    double x = _leftMargin;
    if (rtl) {
        x = (double)(long long)numPages * bounds.size.width - (_rightMargin + pageWidth);
    }
    double stepX = rtl ? -bounds.size.width : bounds.size.width;

    for (ECPage *page in pages) {
        CALayer *pageLayer = [page layer];
        pageLayer.frame = CGRectMake(x, 0.0, pageWidth, pageHeight);
        [source layoutPage:page forPager:_pager];
        x += stepX;
    }

    [_scrollLayer scrollToPoint:CGPointMake((double)_currentPageIndex * bounds.size.width, 0.0)];

    BOOL changed = ECDisableActionsBegin();
    unsigned long long singleCheck = (numPages ^ 1) | ((_pagerControlVisibility & ~1ULL) ^ 2);
    BOOL hideControl = (_pagerControlVisibility == 1) || (singleCheck == 0);
    [_controlLayer setHidden:hideControl];

    double controlY = floor(_bottomMargin * 0.5 - 7.5);
    if (controlY < 0.0) {
        controlY = 0.0;
    }
    _controlLayer.frame = CGRectMake(0.0, controlY, bounds.size.width, 15.0);
    [_controlLayer layout];
    ECDisableActionsEnd(changed);
}

- (void)invalidate {
    [self setScrollValue:0.0];
    [self setCurrentPageIndex:0];
    [self layout];
}

- (void)scrollToPageIndex:(unsigned long long)index {
    unsigned long long pageCount = [[_pager pages] count];
    if (index >= pageCount) {
        return;
    }

    [CATransaction begin];

    double duration;
    if ([gDockGlobals slowMotionAllowed] && [ECModalEventController shiftKeyDown]) {
        duration = 5.0;
    } else {
        if (sSpringboardPageDuration < 0.0f) {
            sSpringboardPageDuration = LPDockPrefFloat(@"springboard-page-duration", 0.5f);
        }
        duration = (double)sSpringboardPageDuration;
    }
    [CATransaction setAnimationDuration:duration];
    [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithControlPoints:0.0f :0.0f :0.35841f :1.0019f]];

    double scrollWidth = _scrollLayer ? _scrollLayer.bounds.size.width : 0.0;
    unsigned long long targetSlot = _layoutRTL ? (pageCount - 1 - index) : index;
    [_scrollLayer scrollToPoint:CGPointMake((double)targetSlot * scrollWidth, 0.0)];
    [_controlLayer layout];

    [CATransaction commit];
}

- (BOOL)leftMouseDown:(id)event {
    ECEvent *ev = (ECEvent *)event;
    _startScrollValue = [self scrollValue];
    _startLocation = [ev location];
    _lastLocation = _startLocation;
    _lastTime = [ev time];
    _isDragScrolling = 0;
    return YES;
}

- (BOOL)leftMouseDragged:(id)event {
    ECEvent *ev = (ECEvent *)event;
    if (!_isDragScrolling) {
        CGPoint loc = [ev location];
        if (fabs(_startLocation.x - loc.x) >= 3.0) {
            _isDragScrolling = 1;
        }
    }
    if (_isDragScrolling) {
        BOOL changed = ECDisableActionsBegin();
        CGPoint loc = [ev location];
        [self setScrollValue:(_startLocation.x - loc.x) + _startScrollValue];
        ECDisableActionsEnd(changed);
    }
    return YES;
}

- (BOOL)leftMouseUp:(id)event {
    if (_isDragScrolling) {
        ECEvent *ev = (ECEvent *)event;
        double curScroll = [self scrollValue];
        CGPoint loc = [ev location];
        double dx = loc.x - _lastLocation.x;
        double dy = loc.y - _lastLocation.y;
        unsigned long long dt = [ev time] - _lastTime;
        double velocity = (dt > 0) ? (sqrt(dx * dx + dy * dy) / (double)dt) * 10000000.0 : 0.0;
        if (velocity <= 2.0) {
            [self scrollToPageIndex:[self currentPageIndex]];
        } else {
            BOOL rtl = [self layoutRTL];
            unsigned long long pageCount = [[_pager pages] count];
            if (pageCount > 0) {
                if (curScroll < 0.0) {
                    unsigned long long target = rtl ? (pageCount - 1) : 0;
                    [self setCurrentPageIndex:target];
                } else {
                    long long curIndex = (long long)[self currentPageIndex];
                    unsigned long long target;
                    if (!rtl) {
                        unsigned long long next = (unsigned long long)(curIndex + ((_startScrollValue < curScroll) ? 1 : -1));
                        target = (next < pageCount) ? next : (pageCount - 1);
                    } else {
                        long long next = curIndex + ((curScroll <= _startScrollValue) ? 1 : -1);
                        target = (next > 0) ? (unsigned long long)next : 0;
                    }
                    [self setCurrentPageIndex:target];
                }
            }
        }
    }
    _isDragScrolling = 0;
    return YES;
}

- (BOOL)gesture:(id)event {
    ECEvent *ev = (ECEvent *)event;
    long long gestureType = [ev gestureType];
    if (gestureType == 6) {
        unsigned long long phase = [ev gesturePhase];
        if (phase & 1) {
            _isGestureScrolling = 1;
            _startScrollValue = [self scrollValue];
            _startLocation = [ev location];
            _lastLocation = _startLocation;
            _lastTime = [ev time];
            _cummulativeDelta = 0.0;
        } else if (phase & 4) {
            _isGestureScrolling = 0;
            double curScroll = [self scrollValue];
            double diff = curScroll - _startScrollValue;
            unsigned long long dt = [ev time] - _lastTime;
            double velocity = (dt > 0) ? (sqrt(diff * diff) / (double)dt) * 10000000.0 : 0.0;
            if (velocity <= 2.0) {
                [self scrollToPageIndex:[self currentPageIndex]];
            } else {
                BOOL rtl = [self layoutRTL];
                unsigned long long pageCount = [[_pager pages] count];
                if (pageCount > 0) {
                    if (curScroll < 0.0) {
                        unsigned long long target = rtl ? (pageCount - 1) : 0;
                        [self setCurrentPageIndex:target];
                    } else {
                        long long curIndex = (long long)[self currentPageIndex];
                        unsigned long long target;
                        if (!rtl) {
                            unsigned long long next = (unsigned long long)(curIndex + ((_startScrollValue < curScroll) ? 1 : -1));
                            target = (next < pageCount) ? next : (pageCount - 1);
                        } else {
                            long long next = curIndex + ((curScroll <= _startScrollValue) ? 1 : -1);
                            target = (next > 0) ? (unsigned long long)next : 0;
                        }
                        [self setCurrentPageIndex:target];
                    }
                }
            }
        }
    } else if (gestureType == 0x10) {
        long long navType = [event navigationGestureType];
        switch (navType) {
            case 0:
            case 2:
                [self setCurrentPageIndex:[self currentPageIndex] - 1];
                break;
            case 1:
            case 3:
                [self setCurrentPageIndex:[self currentPageIndex] + 1];
                break;
            default:
                break;
        }
    }
    return NO;
}

- (BOOL)scrollWheel:(id)event {
    double dx = [event deviceDeltaX];
    double dy = [event deviceDeltaY];
    if (_isGestureScrolling && ![event isMomentum]) {
        if (dx != 0.0 || dy != 0.0) {
            BOOL changed = ECDisableActionsBegin();
            [self setScrollValue:[self scrollValue] + dx];
            ECDisableActionsEnd(changed);
        }
    }
    return YES;
}

- (id)controlLayer {
    return _controlLayer;
}

- (id)scrollLayer {
    return _scrollLayer;
}

- (double)leftMargin {
    return _leftMargin;
}

- (void)setLeftMargin:(double)margin {
    _leftMargin = margin;
}

- (double)rightMargin {
    return _rightMargin;
}

- (void)setRightMargin:(double)margin {
    _rightMargin = margin;
}

- (double)topMargin {
    return _topMargin;
}

- (void)setTopMargin:(double)margin {
    _topMargin = margin;
}

- (double)bottomMargin {
    return _bottomMargin;
}

- (void)setBottomMargin:(double)margin {
    _bottomMargin = margin;
}

- (unsigned long long)currentPageIndex {
    return _currentPageIndex;
}

- (long long)pagerControlVisibility {
    return _pagerControlVisibility;
}

- (void)setPagerControlVisibility:(long long)visibility {
    _pagerControlVisibility = visibility;
}

- (BOOL)layoutRTL {
    return _layoutRTL;
}

@end
