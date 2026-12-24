//
//  NotificationViewController.h
//  HJTaskDemoNotification
//

#import <UIKit/UIKit.h>
#import <UserNotificationsUI/UserNotificationsUI.h>

/// The principal class of the notification content extension, see NSExtension in Info.plist.
@interface NotificationViewController : UIViewController <UNNotificationContentExtension>
@end
