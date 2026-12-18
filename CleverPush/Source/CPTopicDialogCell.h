#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface CPTopicDialogCell : UITableViewCell

@property (weak, nonatomic) IBOutlet NSLayoutConstraint *leadingConstraints;
@property (weak, nonatomic) IBOutlet UISwitch *operatableSwitch;
@property (weak, nonatomic) IBOutlet UILabel *titleText;
@property (weak, nonatomic) IBOutlet UILabel *descriptionText;
@property (weak, nonatomic) IBOutlet UILabel *topicHighlighter;

- (void)createSeparator;
- (void)updateSeparatorWithTopicHighlighter;
- (void)hideSeprator :(BOOL) isHidden;
- (void)configureTitle:(NSString *)title description:(NSString * _Nullable)description;

@end
NS_ASSUME_NONNULL_END
