// Nintendo Switch Online-inspired Save States ("Suspend Points") panel & menu for macOS (included by front_mac.m).
#pragma once
#import <Cocoa/Cocoa.h>
#include "hle_savestate.h"

@interface DmSaveSlotCardView : NSView
@property (nonatomic) dm_ss_slot_info_t info;
@property (nonatomic, copy) void (^onHopIn)(int slot);
@property (nonatomic, copy) void (^onSave)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
@end

@implementation DmSaveSlotCardView {
    NSImageView *_imgView;
    NSTextField *_badge;
    NSTextField *_livePill;
    NSTextField *_timeLabel;
    NSTextField *_sizeLabel;
    NSButton *_actionBtn;
    NSButton *_moreBtn;
    NSTextField *_emptyLabel;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 12.0;
    self.layer.masksToBounds = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.95].CGColor;

    _imgView = [[NSImageView alloc] initWithFrame:self.bounds];
    _imgView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _imgView.imageScaling = NSImageScaleAxesIndependently;
    _imgView.wantsLayer = YES;
    _imgView.layer.contentsGravity = kCAGravityResizeAspectFill;
    [self addSubview:_imgView];

    // Dark gradient scrim at bottom
    NSView *scrim = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 58)];
    scrim.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    scrim.wantsLayer = YES;
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.colors = @[
        (id)[NSColor colorWithWhite:0 alpha:0.86].CGColor,
        (id)[NSColor colorWithWhite:0 alpha:0.0].CGColor,
    ];
    grad.startPoint = CGPointMake(0.5, 0.0);
    grad.endPoint = CGPointMake(0.5, 1.0);
    grad.frame = scrim.bounds;
    grad.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [scrim.layer addSublayer:grad];
    [self addSubview:scrim];

    _badge = [NSTextField labelWithString:@"SLOT 1"];
    _badge.font = [NSFont systemFontOfSize:10 weight:NSFontWeightHeavy];
    _badge.textColor = NSColor.whiteColor;
    _badge.wantsLayer = YES;
    _badge.layer.cornerRadius = 8;
    _badge.layer.masksToBounds = YES;
    _badge.alignment = NSTextAlignmentCenter;
    _badge.frame = NSMakeRect(8, frame.size.height - 25, 54, 16);
    _badge.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    [self addSubview:_badge];

    _livePill = [NSTextField labelWithString:@"● LIVE"];
    _livePill.font = [NSFont systemFontOfSize:9.5 weight:NSFontWeightBold];
    _livePill.textColor = [NSColor colorWithRed:0.35 green:0.95 blue:0.58 alpha:1.0];
    _livePill.wantsLayer = YES;
    _livePill.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.65].CGColor;
    _livePill.layer.cornerRadius = 8;
    _livePill.layer.masksToBounds = YES;
    _livePill.alignment = NSTextAlignmentCenter;
    _livePill.frame = NSMakeRect(67, frame.size.height - 25, 48, 16);
    _livePill.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    [self addSubview:_livePill];

    _moreBtn = [NSButton buttonWithTitle:@"•••" target:self action:@selector(showCardMenu:)];
    _moreBtn.bordered = NO;
    _moreBtn.wantsLayer = YES;
    _moreBtn.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.62].CGColor;
    _moreBtn.layer.cornerRadius = 8;
    _moreBtn.attributedTitle = [[NSAttributedString alloc] initWithString:@"•••" attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightBold],
        NSForegroundColorAttributeName: NSColor.whiteColor,
    }];
    _moreBtn.frame = NSMakeRect(frame.size.width - 34, frame.size.height - 25, 26, 16);
    _moreBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [self addSubview:_moreBtn];

    _timeLabel = [NSTextField labelWithString:@""];
    _timeLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    _timeLabel.textColor = NSColor.whiteColor;
    _timeLabel.frame = NSMakeRect(10, 20, frame.size.width - 96, 16);
    _timeLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self addSubview:_timeLabel];

    _sizeLabel = [NSTextField labelWithString:@""];
    _sizeLabel.font = [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightMedium];
    _sizeLabel.textColor = [NSColor colorWithWhite:1 alpha:0.72];
    _sizeLabel.frame = NSMakeRect(10, 6, frame.size.width - 96, 14);
    _sizeLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self addSubview:_sizeLabel];

    _actionBtn = [NSButton buttonWithTitle:@"▶ Hop In" target:self action:@selector(cardPrimaryAction:)];
    _actionBtn.bezelStyle = NSBezelStyleRounded;
    _actionBtn.font = [NSFont systemFontOfSize:11 weight:NSFontWeightBold];
    _actionBtn.frame = NSMakeRect(frame.size.width - 82, 8, 72, 24);
    _actionBtn.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [self addSubview:_actionBtn];

    _emptyLabel = [NSTextField labelWithString:@"+ Save State"];
    _emptyLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    _emptyLabel.textColor = [NSColor colorWithWhite:1 alpha:0.62];
    _emptyLabel.alignment = NSTextAlignmentCenter;
    _emptyLabel.frame = NSMakeRect(10, (frame.size.height - 20) / 2.0, frame.size.width - 20, 20);
    _emptyLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin | NSViewMaxYMargin;
    [self addSubview:_emptyLabel];

    return self;
}

- (void)applyInfo:(dm_ss_slot_info_t)info {
    _info = info;
    BOOL quick = (info.slot == 0);
    NSColor *accent = quick
        ? [NSColor colorWithRed:0.96 green:0.75 blue:0.24 alpha:1.0]
        : [NSColor colorWithRed:0.90 green:0.08 blue:0.14 alpha:1.0];

    _badge.stringValue = quick ? @"QUICK" : [NSString stringWithFormat:@"SLOT %d", info.slot];
    _badge.layer.backgroundColor = accent.CGColor;

    if (info.occupied) {
        self.layer.borderColor = (info.live_session ? accent : [NSColor colorWithWhite:1 alpha:0.22]).CGColor;
        self.layer.borderWidth = info.live_session ? 2.0 : 1.0;
        _emptyLabel.hidden = YES;
        _imgView.hidden = NO;
        _moreBtn.hidden = NO;
        _livePill.hidden = !info.live_session;
        _actionBtn.hidden = !info.live_session;

        NSImage *img = info.thumb_path[0] ? [[NSImage alloc] initWithContentsOfFile:@(info.thumb_path)] : nil;
        _imgView.image = img;

        NSTimeInterval dt = [[NSDate date] timeIntervalSince1970] - (double)info.timestamp_unix;
        if (info.timestamp_unix == 0) _timeLabel.stringValue = @(info.label);
        else if (dt < 10) _timeLabel.stringValue = @"Just now";
        else if (dt < 60) _timeLabel.stringValue = [NSString stringWithFormat:@"%ds ago", (int)dt];
        else if (dt < 3600) _timeLabel.stringValue = [NSString stringWithFormat:@"%dm ago", (int)(dt / 60)];
        else _timeLabel.stringValue = [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600)];

        if (info.compressed_bytes > 0) {
            double mb = (double)info.compressed_bytes / 1048576.0;
            _sizeLabel.stringValue = mb < 1.0
                ? [NSString stringWithFormat:@"%.0f KB", (double)info.compressed_bytes / 1024.0]
                : [NSString stringWithFormat:@"%.1f MB · %u thr", mb, info.thread_count];
        } else {
            _sizeLabel.stringValue = @"";
        }
    } else {
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        self.layer.borderWidth = 1.0;
        _imgView.image = nil;
        _imgView.hidden = YES;
        _livePill.hidden = YES;
        _moreBtn.hidden = YES;
        _actionBtn.hidden = YES;
        _timeLabel.stringValue = @"";
        _sizeLabel.stringValue = @"";
        _emptyLabel.hidden = NO;
        _emptyLabel.stringValue = [NSString stringWithFormat:@"+ Save to Slot %d", info.slot];
    }
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (_info.occupied) {
        if (_info.live_session && self.onHopIn) self.onHopIn(_info.slot);
    } else {
        if (self.onSave) self.onSave(_info.slot);
    }
}

- (void)cardPrimaryAction:(id)sender {
    (void)sender;
    if (_info.occupied && _info.live_session && self.onHopIn) self.onHopIn(_info.slot);
}

- (void)showCardMenu:(id)sender {
    NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
    if (_info.live_session) {
        [m addItemWithTitle:@"Hop In (Resume State)" action:@selector(menuHopIn:) keyEquivalent:@""].target = self;
    }
    [m addItemWithTitle:@"Overwrite with Current Moment" action:@selector(menuOverwrite:) keyEquivalent:@""].target = self;
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Delete Save State" action:@selector(menuDelete:) keyEquivalent:@""].target = self;
    [NSMenu popUpContextMenu:m withEvent:NSApp.currentEvent forView:sender];
}
- (void)menuHopIn:(id)s { (void)s; if (self.onHopIn) self.onHopIn(_info.slot); }
- (void)menuOverwrite:(id)s { (void)s; if (self.onSave) self.onSave(_info.slot); }
- (void)menuDelete:(id)s { (void)s; if (self.onDelete) self.onDelete(_info.slot); }
@end

@interface DmSaveStatesPanel : NSPanel
- (void)refresh;
@end

@implementation DmSaveStatesPanel {
    NSMutableArray<DmSaveSlotCardView *> *_cards;
    NSTextField *_statusLabel;
}

- (instancetype)init {
    NSRect r = NSMakeRect(0, 0, 860, 368);
    self = [super initWithContentRect:r
                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskHUDWindow
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) return nil;
    self.title = @"Suspend Points — Save States";
    self.floatingPanel = YES;
    self.releasedWhenClosed = NO;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:r];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    self.contentView = bg;

    NSTextField *hdr = [NSTextField labelWithString:@"SUSPEND POINTS"];
    hdr.font = [NSFont systemFontOfSize:11 weight:NSFontWeightHeavy];
    hdr.textColor = NSColor.whiteColor;
    hdr.wantsLayer = YES;
    hdr.layer.backgroundColor = [NSColor colorWithRed:0.90 green:0.08 blue:0.14 alpha:1.0].CGColor;
    hdr.layer.cornerRadius = 9;
    hdr.layer.masksToBounds = YES;
    hdr.alignment = NSTextAlignmentCenter;
    hdr.frame = NSMakeRect(16, 328, 122, 18);
    [bg addSubview:hdr];

    _statusLabel = [NSTextField labelWithString:@"Click any screenshot to hop straight back in, or click an empty slot to save."];
    _statusLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _statusLabel.textColor = [NSColor colorWithWhite:1 alpha:0.78];
    _statusLabel.frame = NSMakeRect(150, 329, 520, 17);
    [bg addSubview:_statusLabel];

    NSButton *newBtn = [NSButton buttonWithTitle:@"+ Quick Save" target:self action:@selector(quickSavePressed:)];
    newBtn.bezelStyle = NSBezelStyleRounded;
    newBtn.frame = NSMakeRect(724, 323, 120, 28);
    [bg addSubview:newBtn];

    _cards = [NSMutableArray array];
    const CGFloat pad = 16, gap = 14, cw = 196, ch = 132;
    for (int i = 0; i < DM_SS_MAX_SLOTS; i++) {
        int col = i % 4, row = i / 4;
        CGFloat x = pad + col * (cw + gap);
        CGFloat y = 304 - (row + 1) * ch - row * gap;
        DmSaveSlotCardView *card = [[DmSaveSlotCardView alloc] initWithFrame:NSMakeRect(x, y, cw, ch)];
        __weak DmSaveStatesPanel *weakSelf = self;
        card.onHopIn = ^(int slot) { [weakSelf doLoad:slot]; };
        card.onSave = ^(int slot) { [weakSelf doSave:slot]; };
        card.onDelete = ^(int slot) {
            dm_ss_delete_slot(slot);
            [weakSelf refresh];
        };
        [bg addSubview:card];
        [_cards addObject:card];
    }
    [self center];
    [self refresh];
    return self;
}

static void ss_mac_panel_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    DmSaveStatesPanel *panel = (__bridge_transfer DmSaveStatesPanel *)user;
    NSString *text = msg && *msg ? @(msg) : (ok ? @"Done" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        panel->_statusLabel.stringValue = text;
        [panel refresh];
        if (is_load && ok) [panel orderOut:nil];
        (void)slot;
    });
}

- (void)quickSavePressed:(id)sender {
    (void)sender;
    [self doSave:dm_ss_find_next_empty_slot()];
}

- (void)doSave:(int)slot {
    _statusLabel.stringValue = [NSString stringWithFormat:@"Capturing Slot %d…", slot];
    if (!dm_ss_request_save(slot, ss_mac_panel_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _statusLabel.stringValue = @"Save already in progress";
    }
}

- (void)doLoad:(int)slot {
    _statusLabel.stringValue = [NSString stringWithFormat:@"Hopping into Slot %d…", slot];
    if (!dm_ss_request_load(slot, ss_mac_panel_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _statusLabel.stringValue = @"Slot unavailable in this session";
    }
}

- (void)refresh {
    dm_ss_slot_info_t info[DM_SS_MAX_SLOTS + 1];
    dm_ss_list_slots(info, DM_SS_MAX_SLOTS + 1);
    for (int i = 0; i < DM_SS_MAX_SLOTS && i < (int)_cards.count; i++) {
        [_cards[i] applyInfo:info[i + 1]];
    }
}
@end

static DmSaveStatesPanel *g_ss_panel;

@interface DmSaveStatesMenuTarget : NSObject
@end
@implementation DmSaveStatesMenuTarget
static void ss_mac_toast_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    (void)slot; (void)is_load; (void)user;
    NSString *text = msg && *msg ? @(msg) : (ok ? @"Done" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        shot_toast(text, 0);
        if (g_ss_panel) [g_ss_panel refresh];
    });
}
- (void)openGallery:(id)sender {
    (void)sender;
    if (!g_ss_panel) g_ss_panel = [DmSaveStatesPanel new];
    [g_ss_panel refresh];
    [g_ss_panel makeKeyAndOrderFront:nil];
}
- (void)quickSave:(id)sender {
    (void)sender;
    shot_toast(@"Quick Saving…", 1);
    dm_ss_request_save(DM_SS_QUICK_SLOT, ss_mac_toast_cb, NULL);
}
- (void)quickLoad:(id)sender {
    (void)sender;
    shot_toast(@"Loading Quick Save…", 1);
    dm_ss_request_load(DM_SS_QUICK_SLOT, ss_mac_toast_cb, NULL);
}
@end
static DmSaveStatesMenuTarget *g_ss_target;
