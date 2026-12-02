//
//  SBPrefStyle.m
//
#import "SBPrefStyle.h"

static void SBGradientColors(SBTileColor c, UIColor **top, UIColor **bottom) {
    switch (c) {
        case SBTileBlue:   *top = [UIColor colorWithRed:0.243 green:0.627 blue:1.000 alpha:1]; *bottom = [UIColor colorWithRed:0.039 green:0.424 blue:0.961 alpha:1]; break;
        case SBTileGreen:  *top = [UIColor colorWithRed:0.369 green:0.878 blue:0.478 alpha:1]; *bottom = [UIColor colorWithRed:0.133 green:0.702 blue:0.290 alpha:1]; break;
        case SBTileOrange: *top = [UIColor colorWithRed:1.000 green:0.714 blue:0.290 alpha:1]; *bottom = [UIColor colorWithRed:0.961 green:0.529 blue:0.122 alpha:1]; break;
        case SBTilePurple: *top = [UIColor colorWithRed:0.812 green:0.486 blue:0.969 alpha:1]; *bottom = [UIColor colorWithRed:0.631 green:0.243 blue:0.878 alpha:1]; break;
        case SBTilePink:   *top = [UIColor colorWithRed:1.000 green:0.373 blue:0.502 alpha:1]; *bottom = [UIColor colorWithRed:0.886 green:0.169 blue:0.322 alpha:1]; break;
        case SBTileTeal:   *top = [UIColor colorWithRed:0.373 green:0.851 blue:0.918 alpha:1]; *bottom = [UIColor colorWithRed:0.122 green:0.659 blue:0.769 alpha:1]; break;
        case SBTileRed:    *top = [UIColor colorWithRed:1.000 green:0.420 blue:0.420 alpha:1]; *bottom = [UIColor colorWithRed:0.878 green:0.188 blue:0.227 alpha:1]; break;
        default:           *top = [UIColor colorWithRed:0.557 green:0.557 blue:0.576 alpha:1]; *bottom = [UIColor colorWithRed:0.388 green:0.388 blue:0.400 alpha:1]; break;
    }
}

UIImage *SBTileImage(SBTileColor color, NSString *symbolName) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });

    NSString *key = [NSString stringWithFormat:@"%ld|%@", (long)color, symbolName ?: @""];
    UIImage *hit = cache[key];
    if (hit) return hit;

    CGSize size = CGSizeMake(29, 29);
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef g = ctx.CGContext;
        UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 29, 29)
                                                           cornerRadius:7.5];
        [clip addClip];

        UIColor *top = nil, *bottom = nil;
        SBGradientColors(color, &top, &bottom);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[8];
        const CGFloat *t = CGColorGetComponents(top.CGColor);
        const CGFloat *b = CGColorGetComponents(bottom.CGColor);
        comps[0] = t[0]; comps[1] = t[1]; comps[2] = t[2]; comps[3] = 1;
        comps[4] = b[0]; comps[5] = b[1]; comps[6] = b[2]; comps[7] = 1;
        CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, NULL, 2);
        CGContextDrawLinearGradient(g, grad, CGPointMake(0, 0), CGPointMake(0, 29), 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);

        if (symbolName.length) {
            UIImageSymbolConfiguration *cfg =
                [UIImageSymbolConfiguration configurationWithPointSize:16
                                                                weight:UIImageSymbolWeightSemibold];
            UIImage *sym = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
            if (sym) {
                sym = [sym imageWithTintColor:[UIColor whiteColor]
                                renderingMode:UIImageRenderingModeAlwaysOriginal];
                [sym drawInRect:CGRectMake(6.5, 6.5, 16, 16)];
            }
        }
    }];

    if (img) cache[key] = img;
    return img;
}

UILabel *SBBadgeLabel(NSString *text, UIColor *bg, UIColor *fg) {
    UILabel *lab = [[UILabel alloc] init];
    lab.text = text;
    lab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    lab.textColor = fg;
    lab.backgroundColor = bg;
    lab.textAlignment = NSTextAlignmentCenter;
    lab.layer.cornerRadius = 9;
    lab.layer.masksToBounds = YES;
    [lab sizeToFit];
    CGRect f = lab.frame;
    f.size.width += 14;
    f.size.height = 18;
    lab.frame = f;
    return lab;
}

UITableViewCell *SBCardCell(NSString *title,
                            NSString *subtitle,
                            NSString *value,
                            UIImage *icon,
                            BOOL chevron) {
    static NSString *cid = @"sbcard";
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:cid];

    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    cell.textLabel.textColor = [UIColor labelColor];

    if (subtitle.length) {
        cell.detailTextLabel.text = subtitle;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    } else {
        cell.detailTextLabel.text = nil;
    }

    if (icon) cell.imageView.image = icon;

    if (value.length) {
        UILabel *v = [[UILabel alloc] init];
        v.text = value;
        v.font = [UIFont systemFontOfSize:15];
        v.textColor = [UIColor secondaryLabelColor];
        [v sizeToFit];
        cell.accessoryView = v;
    } else if (chevron) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessoryView = nil;
    } else {
        cell.accessoryView = nil;
    }

    cell.selectionStyle = chevron ? UITableViewCellSelectionStyleDefault
                                  : UITableViewCellSelectionStyleNone;
    return cell;
}
