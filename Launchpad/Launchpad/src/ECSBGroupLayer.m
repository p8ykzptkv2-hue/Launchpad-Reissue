/*
 * Based on static decompilation of macOS Tahoe 26.0 beta 3 Dock.app
 * Launchpad, adapted and fixed up by a frontier coding agent.
 * See Bringup/REPRODUCTION.md and Bringup/SUBAGENT_BATCHES.md
 * to reproduce this pipeline with your favorite agent.
 */

#import "LaunchpadMaster.h"
#import <objc/message.h>

@implementation ECSBGroupLayer

- (id)initWithGroup:(id)group groupPager:(id)groupPager layoutRTL:(BOOL)layoutRTL {
    self = [super initWithPager:groupPager layoutRTL:layoutRTL];
    if (self) {
        [self setMasksToBounds:NO];
        _group = group;

        ECSBPage *page = [group page];
        ECSBPager *parentPager = (ECSBPager *)[page pager];
        ECSBGridLayer *pageLayer = (ECSBGridLayer *)[page layer];

        NSUInteger totalItems = 0;
        for (ECSBPageItem *pageItem in [[(ECSBGroup *)group item] items]) {
            totalItems += [[pageItem items] count];
        }

        NSUInteger cols = (NSUInteger)[pageLayer columns];
        _numberOfColumns = cols;
        float calcRows = ceilf((float)totalItems / (float)cols);
        float maxRows = (float)[pageLayer rows];
        if (calcRows > maxRows) {
            calcRows = maxRows;
        }
        if (calcRows < 1.0f) {
            calcRows = 1.0f;
        }
        _numberOfRows = (NSUInteger)calcRows;

        ECSBEventHandler *eventHandler = [parentPager eventHandler];
        if ((totalItems % _numberOfColumns == 0) && (_numberOfRows < (NSUInteger)[pageLayer rows] - 1)) {
            ECSBDragCapture *dragCapture = [eventHandler dragCapture];
            if (dragCapture && [dragCapture dragging]) {
                _numberOfRows += 1;
            }
        }

        _maskContainerLayer = [CALayer new];
        _maskLayer = [CALayer new];
        [_maskLayer setCornerRadius:36.0];
        if (@available(macOS 10.15, *)) {
            [_maskLayer setCornerCurve:kCACornerCurveContinuous];
        }
        CGColorRef maskBg = CGColorCreateGenericGray(1.0, 1.0);
        [_maskLayer setBackgroundColor:maskBg];
        CGColorRelease(maskBg);
        [_maskContainerLayer setMask:_maskLayer];

        Class backdropCls = NSClassFromString(@"CABackdropLayer");
        _backdropLayer = backdropCls ? [backdropCls new] : [CALayer new];
        CGColorRef backdropBg = CGColorCreateGenericGray(0.9686, 0.5);
        [_backdropLayer setBackgroundColor:backdropBg];
        CGColorRelease(backdropBg);
        [_backdropLayer setCornerRadius:36.0];

        CAFilter *blurFilter = [CAFilter filterWithType:kCAFilterGaussianBlur];
        [blurFilter setValue:@YES forKey:@"inputHardEdges"];
        [blurFilter setValue:@30 forKey:@"inputRadius"];

        CAFilter *satFilter = [CAFilter filterWithType:kCAFilterColorSaturate];
        [satFilter setValue:@(1.8) forKey:@"inputAmount"];

        [_backdropLayer setBackgroundFilters:@[blurFilter, satFilter]];

        _tintLayer = [CALayer new];
        [_tintLayer setName:@"tint"];
        CGColorRef tintBg = CGColorCreateGenericGray(0.9412, 1.0);
        [_tintLayer setBackgroundColor:tintBg];
        CGColorRelease(tintBg);
        [_tintLayer setCompositingFilter:@"darkenBlendMode"];
        [_tintLayer setCornerRadius:36.0];
        [_tintLayer setOpacity:0.0f];

        NSString *title = [[[[group itemLayer] labelLayer] string] copy];
        _labelLayer = [[ECSBLabelLayer alloc] initWithString:title andScaleFactor:[group scaleFactor]];
        [_labelLayer setContentsCenter:CGRectMake(0.5, 0.5, 0.0, 0.0)];
        CATextLayer *textLayer = [_labelLayer textLayer];
        [textLayer setFontSize:28.0];
        [textLayer setAlignmentMode:kCAAlignmentCenter];
        CTFontRef font = CTFontCreateUIFontForLanguage((CTFontUIFontType)0x67, 28.0, NULL);
        [textLayer setFont:font];
        if (font) CFRelease(font);
        [_labelLayer setEventDelegate:group];
        [_labelLayer setScaleFactor:[group scaleFactor]];

        _labelEditLayer = [CALayer new];
        [_labelEditLayer setHidden:YES];
        [_labelEditLayer setEventDelegate:group];

        _leftMargin = 10.0;
        _rightMargin = 10.0;
        _topMargin = 10.0;
        _bottomMargin = 10.0;

        if (gEyeCandyShowBorders) {
            [self setBorderWidth:1.0];
            CGColorRef c1 = CGColorCreateGenericRGB(0.0, 1.0, 0.0, 1.0);
            [self setBorderColor:c1];
            CGColorRelease(c1);

            [_labelLayer setBorderWidth:1.0];
            CGColorRef c2 = CGColorCreateGenericRGB(1.0, 0.0, 0.0, 1.0);
            [_labelLayer setBorderColor:c2];
            CGColorRelease(c2);

            [_labelEditLayer setBorderWidth:1.0];
            CGColorRef c3 = CGColorCreateGenericRGB(0.0, 0.0, 1.0, 1.0);
            [_labelEditLayer setBorderColor:c3];
            CGColorRelease(c3);

            [_controlLayer setBorderWidth:1.0];
            CGColorRef c4 = CGColorCreateGenericRGB(1.0, 1.0, 0.0, 1.0);
            [_controlLayer setBorderColor:c4];
            CGColorRelease(c4);
        }

        [_maskContainerLayer setSublayers:@[_backdropLayer, _tintLayer, _scrollLayer, _controlLayer]];
        [self setSublayers:@[_maskContainerLayer, _labelLayer, _labelEditLayer]];
    }
    return self;
}

- (id)pager {
    return _pager;
}

- (void)_computeVerticalMetricsForRowHeight:(double)rowHeight
                                  pageWidth:(double)pageWidth
                                  pageCount:(NSUInteger)pageCount
                               outAdjBottom:(double *)outAdjBottom
                            outTopAbovePage:(double *)outTopAbovePage {
    double bottomMargin = _bottomMargin;
    if (_pagerControlVisibility == 1 || (_pagerControlVisibility == 3 && pageCount == 1)) {
        bottomMargin -= 15.0;
    }
    // Cap bottom padding below the grid so tall displays (16" MBP, 5K, 6K) don't inflate
    // single-row folders or leave excessive empty space below the last row's labels.
    double adjBottom = bottomMargin - 10.0;
    if (adjBottom > 40.0) {
        adjBottom = 40.0;
    }
    if (adjBottom < 20.0) {
        adjBottom = 20.0;
    }

    // Mirror ECSBItemLayer's bottom-aligned cell layout to measure the empty dead air above
    // Row 0's icon (which grows large on high-resolution displays where iconDim caps at 128pt).
    double colW = (_numberOfColumns > 0) ? (double)(int)(pageWidth / (double)_numberOfColumns) : rowHeight;
    double bottomPad = ceil(rowHeight * 0.125);
    if (bottomPad >= 20.0) {
        bottomPad = 20.0;
    }
    double labelHeight = 17.0;
    double minDim = (colW <= rowHeight) ? colW : rowHeight;
    double avail = minDim - (labelHeight + 24.0);
    unsigned int raw = (unsigned int)(long long)avail;
    unsigned int aligned = raw & 0x7ffffff8u;
    if (aligned > 0x7fu) {
        aligned = 0x80u;
    }
    unsigned int iconSz = ((int)raw > 7) ? aligned : 1u;
    double iconDim = (20.0 <= (double)iconSz) ? (double)iconSz : 20.0;

    double cellTopDead = rowHeight - (bottomPad + labelHeight + iconDim);
    if (cellTopDead < 0.0) {
        cellTopDead = 0.0;
    }
    // Account for macOS squircle transparent top margin (~8.6% of icon canvas) and label baseline padding.
    double iconTopInset = iconDim * 0.086;
    double labelBottomInset = 7.5;

    // Balance the backdrop so visual top padding (backdrop top -> Row 0 icon) matches visual bottom
    // padding (last row label -> backdrop bottom) across all display resolutions and row counts.
    double topAbovePage = round((adjBottom + bottomPad + labelBottomInset) - (cellTopDead + iconTopInset));

    if (outAdjBottom) {
        *outAdjBottom = adjBottom;
    }
    if (outTopAbovePage) {
        *outTopAbovePage = topAbovePage;
    }
}

- (double)preferredHeightForRowHeight:(double)rowHeight width:(double)width {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    id pagerSource = [groupPager pagerSource];
    NSUInteger pageCount = pagerSource ? [pagerSource numberOfPagesForPager:groupPager] : 1;
    double pageWidth = width - (_leftMargin + _rightMargin);
    double adjBottom = 0.0;
    double topAbovePage = 0.0;
    [self _computeVerticalMetricsForRowHeight:rowHeight
                                    pageWidth:pageWidth
                                    pageCount:pageCount
                                 outAdjBottom:&adjBottom
                              outTopAbovePage:&topAbovePage];
    double bgHeight = (double)_numberOfRows * rowHeight + adjBottom + topAbovePage;
    return bgHeight + _topMargin + 30.0;
}

- (CALayer *)hitTest:(CGPoint)p {
    CALayer *hit = [super hitTest:p];
    if (hit && hit != self && hit != _labelLayer && hit != _labelEditLayer) {
        CALayer *cur = hit;
        BOOL inMaskContainer = NO;
        while (cur && cur != self) {
            if (cur == _maskContainerLayer) {
                inMaskContainer = YES;
                break;
            }
            cur = [cur superlayer];
        }
        if (inMaskContainer && _backdropLayer) {
            CGPoint localPt = [self convertPoint:p fromLayer:[self superlayer]];
            CGPoint maskPt = [_maskContainerLayer convertPoint:localPt fromLayer:self];
            if (!CGRectContainsPoint([_backdropLayer frame], maskPt)) {
                return self;
            }
        }
    }
    return hit;
}

- (void)layout {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    id pagerSource = [groupPager pagerSource];
    CGRect bounds = [self bounds];
    NSMutableArray *pages = [groupPager pages];
    NSArray *pageItems = [pagerSource pageItemsForPager:groupPager];
    BOOL rtl = [self layoutRTL];
    NSInteger existingCount = (NSInteger)[pages count];
    NSUInteger pageCount = [pagerSource numberOfPagesForPager:groupPager];

    double adjLeft = _leftMargin;
    double adjRight = _rightMargin;
    double pageWidth = bounds.size.width - (adjRight + adjLeft);

    ECSBGridLayer *parentGrid = (ECSBGridLayer *)[[group page] layer];
    double refRowHeight = parentGrid ? (double)[parentGrid rowHeight] : 0.0;
    if (refRowHeight <= 0.0 && _numberOfRows > 0) {
        refRowHeight = (bounds.size.height - (_topMargin + _bottomMargin + 60.0)) / (double)_numberOfRows;
    }

    double adjBottom = 0.0;
    double topAbovePage = 0.0;
    [self _computeVerticalMetricsForRowHeight:refRowHeight
                                    pageWidth:pageWidth
                                    pageCount:pageCount
                                 outAdjBottom:&adjBottom
                              outTopAbovePage:&topAbovePage];

    if (existingCount < (NSInteger)pageCount) {
        NSUInteger idx = 0;
        for (ECSBPageItem *pageItem in pageItems) {
            if ([pageItem page] == nil) {
                ECSBPage *page = [pagerSource makePageForPager:groupPager atIndex:idx];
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

    double availHeight = bounds.size.height - 30.0;
    double bgHeight = availHeight - _topMargin;
    double pageHeight = bgHeight - (adjBottom + topAbovePage);
    double scrollHeight = (availHeight > pageHeight) ? availHeight : pageHeight;

    [_maskContainerLayer setFrame:bounds];
    [_scrollLayer setFrame:CGRectMake(bounds.origin.x, adjBottom, bounds.size.width, scrollHeight)];

    double pageX = rtl ? ((double)pageCount * bounds.size.width - (adjRight + pageWidth)) : adjLeft;
    double pageStep = rtl ? -bounds.size.width : bounds.size.width;

    for (ECSBPage *page in pages) {
        [[page layer] setFrame:CGRectMake(pageX, 0.0, pageWidth, pageHeight)];
        [pagerSource layoutPage:page forPager:groupPager];
        pageX += pageStep;
    }

    NSUInteger scrollIdx = rtl ? (pageCount - 1 - _currentPageIndex) : _currentPageIndex;
    [_scrollLayer scrollToPoint:CGPointMake((double)scrollIdx * bounds.size.width, 0.0)];

    double bgX = _leftMargin - 20.0;
    double bgW = (bounds.size.width - (_leftMargin + _rightMargin)) + 40.0;
    CGRect bgFrame = CGRectMake(bgX, 0.0, bgW, bgHeight);
    [_backdropLayer setFrame:bgFrame];
    [_tintLayer setFrame:bgFrame];
    [_maskLayer setFrame:bgFrame];

    CGSize labelPrefSize = [_labelLayer preferredFrameSize];
    CGRect contentFrame = CGRectMake(_leftMargin,
                                     _bottomMargin,
                                     bounds.size.width - (_leftMargin + _rightMargin),
                                     bounds.size.height - (_bottomMargin + _topMargin));
    double labelX = (double)(int)(CGRectGetMidX(contentFrame) - labelPrefSize.width * 0.5);
    double labelY = (double)(int)(bgHeight + ((bounds.size.height - bgHeight) - labelPrefSize.height) * 0.5);
    CGRect labelFrame = CGRectMake(labelX, labelY, (double)(int)labelPrefSize.width, (double)(int)labelPrefSize.height);
    [_labelEditLayer setFrame:CGRectInset(labelFrame, -200.0, 0.0)];
    [_labelLayer setFrame:labelFrame];
    [_labelLayer layout];

    BOOL disable = ECDisableActionsBegin();
    BOOL hideControl = YES;
    if (_pagerControlVisibility != 1 && !((_pagerControlVisibility == 2 || _pagerControlVisibility == 3) && pageCount == 1)) {
        hideControl = [groupPager groupShown];
    }
    [_controlLayer setHidden:hideControl];
    double ctrlY = floor((adjBottom + 10.0) * 0.5 - 7.5);
    if (ctrlY < 0.0) {
        ctrlY = 0.0;
    }
    [_controlLayer setFrame:CGRectMake(0.0, ctrlY, bounds.size.width, 15.0)];
    [_controlLayer layout];
    ECDisableActionsEnd(disable);
}

- (void)_showPagerElements:(BOOL)show {
    float opacity = show ? 1.0f : 0.0f;
    [_labelLayer setOpacity:opacity];
    [_labelEditLayer setOpacity:opacity];
    if (!show) {
        ECSBGroup *group = _group;
        ECSBGroupPager *groupPager = [group groupPager];
        [[[groupPager layer] controlLayer] setOpacity:0.0f];
    }
}

- (void)_showItemElements:(BOOL)show {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    ECSBPage *firstPage = [[groupPager pages] firstObject];
    ECSBGridLayer *gridLayer = [firstPage gridLayer];
    for (ECSBItemLayer *itemLayer in [gridLayer itemLayers]) {
        if (!show) {
            [[itemLayer statusLayer] setOpacity:0.0f];
            [[itemLayer progressLayer] setOpacity:0.0f];
            [[itemLayer progressLabelLayer] setOpacity:0.0f];
            [[itemLayer flagLayer] setOpacity:0.0f];
        } else {
            if ([itemLayer status] != nil) {
                [[itemLayer statusLayer] setOpacity:1.0f];
            }
            if ([itemLayer progress] != nil) {
                [[itemLayer progressLayer] setOpacity:1.0f];
                [[itemLayer progressLabelLayer] setOpacity:1.0f];
            }
            if ([itemLayer flagged]) {
                [[itemLayer flagLayer] setOpacity:1.0f];
            }
        }
    }
}

- (void)_showItemLayers {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    ECSBPage *firstPage = [[groupPager pages] firstObject];
    ECSBGridLayer *gridLayer = [firstPage gridLayer];
    for (ECSBItemLayer *itemLayer in [gridLayer itemLayers]) {
        [itemLayer setOpacity:1.0f];
        [[itemLayer labelLayer] setOpacity:1.0f];
    }
}

- (void)_removeItemLayerFilters {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    ECSBPage *firstPage = [[groupPager pages] firstObject];
    ECSBGridLayer *gridLayer = [firstPage gridLayer];
    for (ECSBItemLayer *itemLayer in [gridLayer itemLayers]) {
        [[itemLayer imageLayer] setMinificationFilter:kCAFilterLinear];
    }
}

- (void)_minimizePagerElements {
    ECSBGroup *group = _group;
    ECSBGroupItemLayer *itemLayer = [group itemLayer];
    CGRect itemFrame = itemLayer ? [itemLayer frame] : CGRectZero;
    CGRect labelFrame = _labelLayer ? [_labelLayer frame] : CGRectZero;
    CGRect labelEditFrame = _labelEditLayer ? [_labelEditLayer frame] : CGRectZero;

    double midX = CGRectGetMidX(itemFrame);
    double maxY = CGRectGetMaxY(itemFrame);
    double minY = CGRectGetMinY(itemFrame);

    CGRect targetLabelRect = CGRectMake(midX - labelFrame.size.width * 0.5, maxY, labelFrame.size.width, labelFrame.size.height);
    CGRect targetEditRect = CGRectMake(midX - labelFrame.size.width * 0.5, maxY, labelEditFrame.size.width, labelEditFrame.size.height);

    CALayer *itemSuper = [itemLayer superlayer];
    [_labelLayer setFrame:[self convertRect:targetLabelRect fromLayer:itemSuper]];
    [_labelEditLayer setFrame:[self convertRect:targetEditRect fromLayer:itemSuper]];

    ECSBGroupPager *groupPager = [group groupPager];
    CALayer *controlLayer = [[groupPager layer] controlLayer];
    CGRect controlFrame = controlLayer ? [controlLayer frame] : CGRectZero;
    CGRect targetCtrlRect = CGRectMake(midX - controlFrame.size.width * 0.5, minY, controlFrame.size.width, controlFrame.size.height);
    CALayer *ctrlSuper = [controlLayer superlayer];
    CGRect convertedCtrl = ctrlSuper ? [ctrlSuper convertRect:targetCtrlRect fromLayer:itemSuper] : CGRectZero;
    [controlLayer setFrame:convertedCtrl];
}

- (void)_minimizeItemLayers {
    ECSBGroup *group = _group;
    ECSBGroupPager *groupPager = [group groupPager];
    ECSBGroupItemLayer *groupItemLayer = [group itemLayer];
    ECSBPage *firstPage = [[groupPager pages] firstObject];
    ECSBGridLayer *gridLayer = [firstPage gridLayer];
    if (!gridLayer) {
        return;
    }

    CALayer *miniGridLayer = [groupItemLayer miniGridLayer];
    BOOL rtl = [group layoutRTL];
    CGRect miniFrame = miniGridLayer ? [miniGridLayer frame] : CGRectZero;
    CGRect miniRect = [self convertRect:miniFrame fromLayer:[miniGridLayer superlayer]];

    NSUInteger cellW = (NSUInteger)(miniRect.size.width / 3.0);
    NSUInteger cellH = (NSUInteger)(miniRect.size.height / 3.0);
    NSInteger gridCols = [gridLayer columns];

    double startX = rtl ? (CGRectGetMaxX(miniRect) - ((double)cellW + 2.0)) : (miniRect.origin.x + 2.0);
    double stepX = rtl ? -(double)cellW : (double)cellW;
    double overflowStartX = startX + (rtl ? -(double)(cellW * 3) : (double)(cellW * 3));

    double topY = miniRect.origin.y + miniRect.size.height;
    double y = (topY + 2.0) - (double)cellH;
    double overflowY = (topY + 2.0) - (double)(cellH * 2);
    double iconW = (double)((NSInteger)cellW - 4);
    double iconH = (double)((NSInteger)cellH - 4);

    NSArray *itemLayers = [gridLayer itemLayers];
    NSUInteger idx = 0;
    int col = 0;
    double x = startX;
    BOOL startedOverflow = NO;

    for (ECSBItemLayer *itemLayer in itemLayers) {
        CGRect imgTarget = CGRectMake(x, y, iconW, iconH);
        CGRect convertedImg = [self convertRect:imgTarget toLayer:itemLayer];
        [[itemLayer imageLayer] setFrame:convertedImg];

        CALayer *labelLayer = [itemLayer labelLayer];
        CGRect lblFrame = labelLayer ? [labelLayer frame] : CGRectZero;
        CGRect lblTarget = CGRectMake((double)(int)((x + iconW * 0.5) - lblFrame.size.width * 0.5),
                                      y - lblFrame.size.height,
                                      lblFrame.size.width,
                                      lblFrame.size.height);
        [labelLayer setFrame:[self convertRect:lblTarget toLayer:itemLayer]];

        if (idx < 9) {
            [[itemLayer imageLayer] setMinificationFilter:@"lanczos"];
            [[itemLayer labelLayer] setOpacity:0.0f];
            col++;
            if (col == 3) {
                y -= (double)cellH;
                col = 0;
                x = startX;
            } else {
                x += stepX;
            }
        } else {
            [itemLayer setOpacity:0.0f];
            [[itemLayer labelLayer] setOpacity:0.0f];
            [[itemLayer imageLayer] setMinificationFilter:kCAFilterLinear];
            if (!startedOverflow) {
                startedOverflow = YES;
                col = 2;
                y = overflowY;
                x = overflowStartX;
            } else {
                col++;
                if ((NSInteger)col == gridCols) {
                    y -= (double)cellH;
                    col = 0;
                    x = startX;
                } else {
                    x += stepX;
                }
            }
        }
        idx++;
    }
}

- (void)prepareForAnimatedShow {
    [self layout];
    ECSBGroup *group = _group;
    ECSBGroupItemLayer *itemLayer = [group itemLayer];
    CALayer *itemBackdrop = [itemLayer backdropLayer];

    CGRect itemFrame = itemLayer ? [itemLayer frame] : CGRectZero;
    [_maskContainerLayer setFrame:[self convertRect:itemFrame fromLayer:[itemLayer superlayer]]];

    CGRect backdropFrame = itemBackdrop ? [itemBackdrop frame] : CGRectZero;
    CGRect convertedBackdrop = _maskContainerLayer ? [_maskContainerLayer convertRect:backdropFrame fromLayer:[itemBackdrop superlayer]] : CGRectZero;
    [_maskLayer setFrame:convertedBackdrop];
    [_backdropLayer setFrame:convertedBackdrop];
    [_tintLayer setFrame:convertedBackdrop];

    CGFloat cornerRadius = [itemBackdrop cornerRadius];
    [_maskLayer setCornerRadius:cornerRadius];
    [_backdropLayer setCornerRadius:cornerRadius];
    [_tintLayer setCornerRadius:cornerRadius];

    [self _showPagerElements:NO];
    [self _showItemElements:NO];
    [self _minimizePagerElements];
    [self _minimizeItemLayers];
}

- (void)animatedShow {
    void (^showBlock)(void) = ^{
        [self layout];
        [self _showItemLayers];
        [self _showPagerElements:YES];
        [_maskLayer setCornerRadius:36.0];
        [_backdropLayer setCornerRadius:36.0];
        [_tintLayer setCornerRadius:36.0];
    };

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        CFTimeInterval prevDuration = [CATransaction animationDuration];
        [CATransaction setAnimationDuration:[ECModalEventController shiftKeyDown] ? 0.5 : 0.1];
        ECSBGroup *group = _group;
        ECSBGroupPager *groupPager = [group groupPager];
        [[[groupPager layer] controlLayer] setOpacity:1.0f];
        [self _showItemElements:YES];
        [CATransaction setAnimationDuration:prevDuration];
        BOOL disable = ECDisableActionsBegin();
        [self _removeItemLayerFilters];
        ECDisableActionsEnd(disable);
    }];

    if ([gDockGlobals respondsToSelector:@selector(axReduceMotion)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(gDockGlobals, @selector(axReduceMotion))) {
        BOOL disable = ECDisableActionsBegin();
        showBlock();
        ECDisableActionsEnd(disable);
    } else {
        showBlock();
    }
    [CATransaction commit];
}

- (void)prepareForAnimatedHide {
    ECSBGroup *group = _group;
    ECSBGroupItemLayer *itemLayer = [group itemLayer];
    [[itemLayer miniGridLayer] layerSourceInvalidated:group];
    if ([gDockGlobals respondsToSelector:@selector(axReduceMotion)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(gDockGlobals, @selector(axReduceMotion))) {
        BOOL disable = ECDisableActionsBegin();
        [_labelLayer setHidden:YES];
        [_labelEditLayer setHidden:YES];
        ECDisableActionsEnd(disable);
    }
}

- (void)animatedHide {
    void (^hideBlock)(void) = ^{
        ECSBGroup *group = _group;
        ECSBGroupItemLayer *itemLayer = [group itemLayer];
        CALayer *itemBackdrop = [itemLayer backdropLayer];

        CGRect itemFrame = itemLayer ? [itemLayer frame] : CGRectZero;
        [_maskContainerLayer setFrame:[self convertRect:itemFrame fromLayer:[itemLayer superlayer]]];

        CGRect backdropFrame = itemBackdrop ? [itemBackdrop frame] : CGRectZero;
        CGRect convertedBackdrop = _maskContainerLayer ? [_maskContainerLayer convertRect:backdropFrame fromLayer:[itemBackdrop superlayer]] : CGRectZero;
        [_maskLayer setFrame:convertedBackdrop];
        [_backdropLayer setFrame:convertedBackdrop];
        [_tintLayer setFrame:convertedBackdrop];

        CGFloat cornerRadius = [itemBackdrop cornerRadius];
        [_maskLayer setCornerRadius:cornerRadius];
        [_backdropLayer setCornerRadius:cornerRadius];
        [_tintLayer setCornerRadius:cornerRadius];

        BOOL disable = ECDisableActionsBegin();
        [self _showItemElements:NO];
        ECDisableActionsEnd(disable);

        [self _showPagerElements:NO];
        [self _minimizePagerElements];
        [self _minimizeItemLayers];
    };

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        BOOL disable = ECDisableActionsBegin();
        [self _showPagerElements:YES];
        [self _removeItemLayerFilters];
        ECDisableActionsEnd(disable);
    }];

    if ([gDockGlobals respondsToSelector:@selector(axReduceMotion)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(gDockGlobals, @selector(axReduceMotion))) {
        BOOL disable = ECDisableActionsBegin();
        hideBlock();
        ECDisableActionsEnd(disable);
    } else {
        hideBlock();
    }
    [CATransaction commit];
}

- (BOOL)leftMouseDown:(id)event {
    _mouseDragged = NO;
    _leftMouseDown = YES;
    _mouseDownOutsideGroup = NO;

    CALayer *superlayer = [self superlayer];
    id hitWindow = [event hitWindow];
    CGPoint pt = [superlayer convertPoint:[hitWindow convertPointFromGlobal:[(ECEvent *)event location]] fromLayer:nil];
    CALayer *hit = [self hitTest:pt];
    if (hit == self) {
        _mouseDownOutsideGroup = YES;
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
    if (!_mouseDownOutsideGroup) {
        return [super leftMouseDragged:event];
    }
    return NO;
}

- (BOOL)leftMouseUp:(id)event {
    if (_mouseDownOutsideGroup && !_mouseDragged) {
        ECSBGroup *group = _group;
        [[group pager] setGroupShown:NO];
        return YES;
    }
    _leftMouseDown = NO;
    _mouseDragged = NO;
    return [super leftMouseUp:event];
}

- (BOOL)gesture:(id)event {
    ECSBPager *pager = (ECSBPager *)_pager;
    if (![pager canScroll]) {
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
    CALayer *superlayer = [self superlayer];
    id hitWindow = [event hitWindow];
    CGPoint pt = [superlayer convertPoint:[hitWindow convertPointFromGlobal:[(ECEvent *)event location]] fromLayer:nil];
    CALayer *hit = [self hitTest:pt];
    unsigned long long phase = [event scrollWheelPhase];
    ECSBPager *pager = (ECSBPager *)_pager;
    BOOL rtl = [self layoutRTL];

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

    if (phase == 0x10 /* MayBegin */ || [event isMomentum]) {
        return YES;
    }

    if (hit != self && [pager canScroll]) {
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
                __weak ECSBGroupLayer *weakSelf = self;
                dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_event_handler(timer, ^{
                    ECSBGroupLayer *strongSelf = weakSelf;
                    if (!strongSelf) return;
                    if (strongSelf->_scrollWheelTimer) {
                        dispatch_source_cancel(strongSelf->_scrollWheelTimer);
                    }
                    strongSelf->_scrollWheelTimer = nil;
                    double curScroll = [strongSelf scrollValue];
                    ECPager *p = strongSelf->_pager;
                    NSUInteger pageCount = [[p pages] count];
                    if (pageCount != 0) {
                        if (curScroll < 0.0) {
                            [strongSelf setCurrentPageIndex:rtl ? (pageCount - 1) : 0];
                        } else if (curScroll > 0.0) {
                            NSUInteger curIdx = [strongSelf currentPageIndex];
                            NSUInteger targetIdx;
                            if (rtl) {
                                NSInteger nextIdx = (NSInteger)(curIdx + ((curScroll <= strongSelf->_startScrollValue) ? 2 : 0)) - 1;
                                targetIdx = (nextIdx > 0) ? (NSUInteger)nextIdx : 0;
                            } else {
                                NSUInteger nextIdx = (curIdx + ((strongSelf->_startScrollValue < curScroll) ? 2 : 0)) - 1;
                                targetIdx = (nextIdx < pageCount) ? nextIdx : (pageCount - 1);
                            }
                            [strongSelf setCurrentPageIndex:targetIdx];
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
    }
    return YES;
}

- (id)group {
    return _group;
}

- (id)labelLayer {
    return _labelLayer;
}

- (id)labelEditLayer {
    return _labelEditLayer;
}

- (unsigned long long)numberOfColumns {
    return _numberOfColumns;
}

- (unsigned long long)numberOfRows {
    return _numberOfRows;
}

- (id)backdropLayer {
    return _backdropLayer;
}

@end
