/****************************************************************************
 Copyright (c) 2018-2022 Xiamen Yaji Software Co., Ltd.

 http://www.cocos.com

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated engine source code (the "Software"), a limited,
 worldwide, royalty-free, non-assignable, revocable and non-exclusive license
 to use Cocos Creator solely to develop games on your target platforms. You shall
 not use Cocos Creator software for developing other software or tools that's
 used for developing games. You are not granted to publish, distribute,
 sublicense, and/or sell copies of Cocos Creator.

 The software or tools in this License Agreement are licensed, not sold.
 Xiamen Yaji Software Co., Ltd. reserves all rights not expressly granted to you.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 THE SOFTWARE.
****************************************************************************/

/************************************************************
 TODO: New implementation of iOS inputbox
 UI Structure:
    ==[|             ][done]== >>> inputAccessoryView
    = q w e r t y u i o p =
    = a s d f g h j k l ; '' =
    = virtual [    ] keyboard = >>> inputView
 
 Further needs:
    Customization of inputbox, developer DIY toolbar.
     ==[Camera][|             ][done]== >>> inputoopeAccessoryView
     = q w e r t y u i o p =
     = a s d f g h j k l ; '' =
     = virtual [    ] keyboard = >>> inputView
    The principle idea is to set inputAccessoryView from JS where developer can bind selector with js callback.
    JS API:
        jsb.InputBox customizeIBox = new jsb.InputBox();
        ibox.addComponent(sendBtn, (ClickEvent: event)=>{...}); automatically set as the last element.
        ibox.addComponent(inputFld, (InputEvent: event)=>{...});
        ibox.setLayout(sendBtn, inputFld);
    JSB binding:
        jsb_addComponent(se::Value){
            ...
            inputBox.addComponent(cpt);
        }
 ************************************************************/

#include "EditBox.h"
#include "cocos/bindings/jswrapper/SeApi.h"
#include "cocos/bindings/manual/jsb_global.h"
#include "engine/EngineEvents.h"
#import <UIKit/UIKit.h>

@interface CustomToolbar : UIView
@property (nonatomic, assign) CGFloat customHeight;
@end

@implementation CustomToolbar
- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, self.customHeight);
}
- (CGSize)sizeThatFits:(CGSize)size {
    return CGSizeMake(size.width, self.customHeight);
}
@end

#define ITEM_MARGIN_WIDTH               10
#define ITEM_MARGIN_HEIGHT              10
#define TEXT_LINE_HEIGHT                40
#define TEXT_VIEW_MAX_LINE_SHOWN        1.5
#define BUTTON_HEIGHT                   (TEXT_LINE_HEIGHT - ITEM_MARGIN_HEIGHT)
#define BUTTON_WIDTH                    60


//TODO: change the proccedure of showing inputbox, possibly become a property
const bool INPUTBOX_HIDDEN = true; // Toggle if Inputbox is visible
/*************************************************************************
 Inner class declarations.
 ************************************************************************/
@interface EditboxManager : NSObject
+ (instancetype)sharedInstance;
- (void)        show:(const cc::EditBox::ShowInfo*)showInfo;
- (void)        hide;
- (UIView*)     getCurrentViewInUse;
- (NSString*)   getCurrentText;
@end

@interface ButtonHandler : NSObject
- (IBAction)    buttonTapped:(UIButton *)button;
@end

@interface TextFieldDelegate : NSObject <UITextFieldDelegate>
- (BOOL)        textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string;
- (void)        textFieldDidChange:(UITextField *)textField;
- (BOOL)        textFieldShouldReturn:(UITextField *)textField;
@end

@interface TextViewDelegate : NSObject <UITextViewDelegate> //Multiline
- (BOOL)        textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text;
- (void)        textViewDidChange:(UITextView *)textView;
@end

/*************************************************************************
 Global variables and functions relative to script engine.
 ************************************************************************/
namespace {
static bool g_isMultiline{false};
static bool g_confirmHold{false};
static int g_maxLength{INT_MAX};
se::Value textInputCallback;

void getTextInputCallback() {
    if (!textInputCallback.isUndefined())
        return;

    auto global = se::ScriptEngine::getInstance()->getGlobalObject();
    se::Value jsbVal;
    if (global->getProperty("jsb", &jsbVal) && jsbVal.isObject()) {
        jsbVal.toObject()->getProperty("onTextInput", &textInputCallback);
        // free globle se::Value before ScriptEngine clean up
        se::ScriptEngine::getInstance()->addBeforeCleanupHook([]() {
            textInputCallback.setUndefined();
        });
    }
}

void callJSFunc(const ccstd::string &type, const ccstd::string &text) {
    getTextInputCallback();

    se::AutoHandleScope scope;
    se::ValueArray args;
    args.push_back(se::Value(type));
    args.push_back(se::Value(text));
    textInputCallback.toObject()->call(args, nullptr);
}

/*************************************************************************
 Global functions as tools to set values
 ************************************************************************/

int getTextInputHeight(bool isMultiLine) {
    if (isMultiLine)
        return TEXT_LINE_HEIGHT * TEXT_VIEW_MAX_LINE_SHOWN;
    else
        return TEXT_LINE_HEIGHT;
}

void setTextFieldKeyboardType(UITextField *textField, const ccstd::string &inputType) {
    if (0 == inputType.compare("password")) {
        textField.secureTextEntry = TRUE;
        textField.keyboardType = UIKeyboardTypeDefault;
    } else {
        textField.secureTextEntry = FALSE;
        if (0 == inputType.compare("email"))
            textField.keyboardType = UIKeyboardTypeEmailAddress;
        else if (0 == inputType.compare("number"))
            textField.keyboardType = UIKeyboardTypeDecimalPad;
        else if (0 == inputType.compare("url"))
            textField.keyboardType = UIKeyboardTypeURL;
        else if (0 == inputType.compare("text"))
            textField.keyboardType = UIKeyboardTypeDefault;
    }
}

void setTextFieldReturnType(UITextField *textField, const ccstd::string &returnType) {
    if (0 == returnType.compare("done"))
        textField.returnKeyType = UIReturnKeyDone;
    else if (0 == returnType.compare("next"))
        textField.returnKeyType = UIReturnKeyNext;
    else if (0 == returnType.compare("search"))
        textField.returnKeyType = UIReturnKeySearch;
    else if (0 == returnType.compare("go"))
        textField.returnKeyType = UIReturnKeyGo;
    else if (0 == returnType.compare("send"))
        textField.returnKeyType = UIReturnKeySend;
}

NSString *getConfirmButtonTitle(const ccstd::string &returnType) {
    NSString *titleKey = [NSString stringWithUTF8String:returnType.c_str()];
    return NSLocalizedString(titleKey, nil); // get i18n string to be the title
}
//
CGRect getSafeAreaRect() {
    UIView *view = UIApplication.sharedApplication.delegate.window.rootViewController.view;
    CGRect viewRect = view.frame;

    // safeAreaInsets is avaible since iOS 11.
    if (@available(iOS 11.0, *)) {
        auto safeAreaInsets = view.safeAreaInsets;

        UIInterfaceOrientation orient = [UIApplication sharedApplication].statusBarOrientation;
        if (UIInterfaceOrientationLandscapeLeft == orient) {
            viewRect.origin.x = 0;
            viewRect.size.width -= safeAreaInsets.left;
            viewRect.size.width -= safeAreaInsets.right;
        } else {
            viewRect.origin.x += safeAreaInsets.left;
            viewRect.size.width -= safeAreaInsets.left;
            viewRect.size.width -= safeAreaInsets.right;
        }
    }

    return viewRect;
}

//TODO: Get hash with different type of showInfo, for example different inputAccessoryView
NSString* getTextInputType(const cc::EditBox::ShowInfo* showInfo) {
    return showInfo->isMultiline?@"textView":@"textField";
}
void onParentViewTouched(const cc::CustomEvent &touchEvent){
    [[EditboxManager sharedInstance] hide];
}
} // namespace

/*************************************************************************
 Class implementations.
 ************************************************************************/
@implementation TextViewDelegate {
    UITextView* tViewOnView;
    UITextView* tViewOnToolbar;
}
- (id) initWithPairs:(UITextView*) inputOnView and:(UITextView*) inputOnToolbar {
    if (self = [super init]) {
        tViewOnView = inputOnView;
        tViewOnToolbar = inputOnToolbar;
    }
    return self;
}
- (BOOL)textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text {
    // REFINE: check length limit before text changed
    return YES;
}
- (void)textViewDidChange:(UITextView *)textView {
    if (textView.markedTextRange != nil)
        return;

    // check length limit after text changed, a little rude
    if (textView.text.length > g_maxLength) {
        NSRange rangeIndex = [textView.text rangeOfComposedCharacterSequenceAtIndex:g_maxLength];
        textView.text = [textView.text substringToIndex:rangeIndex.location];
    }
    tViewOnView.text = textView.text;
    tViewOnToolbar.text = textView.text;
    
    // Auto-resize toolbar based on text content
    if ([textView.superview.superview isKindOfClass:[CustomToolbar class]]) {
        CustomToolbar *toolbar = (CustomToolbar *)textView.superview.superview;
        CGFloat minHeight = 80.0;
        CGFloat maxHeight = 180.0; // Increased max height
        
        CGSize sizeToFit = [textView sizeThatFits:CGSizeMake(textView.bounds.size.width, MAXFLOAT)];
        // The container has top 10, bottom 10 margins, so toolbar target height is text height + 20
        CGFloat targetHeight = sizeToFit.height + 20.0;
        
        if (targetHeight < minHeight) {
            targetHeight = minHeight;
        } else if (targetHeight > maxHeight) {
            targetHeight = maxHeight;
        }
        
        if (fabs(toolbar.customHeight - targetHeight) > 1.0) {
            toolbar.customHeight = targetHeight;
            [toolbar invalidateIntrinsicContentSize];
            
            // Explicitly force the layout of the input accessory view to apply the intrinsic content size change
            [UIView animateWithDuration:0.15 animations:^{
                [toolbar.superview layoutIfNeeded];
            }];
        }
    }

    callJSFunc("input", [textView.text UTF8String]);
}
@end
@implementation TextFieldDelegate {
    UITextField* textFieldOnView;
    UITextField* textFieldOntoolbar;
}

- (id) initWithPairs:(UITextField*) inputOnView and:(UITextField*) inputOnToolbar {
    if (self = [super init]) {
        textFieldOnView = inputOnView;
        textFieldOntoolbar = inputOnToolbar;
        
    }
    return self;
}
- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    // REFINE: check length limit before text changed
    return YES;
}

- (void)textFieldDidChange:(UITextField *)textField {
    if (textField.markedTextRange != nil)
        return;

    // check length limit after text changed, a little rude
    if (textField.text.length > g_maxLength) {
        NSRange rangeIndex = [textField.text rangeOfComposedCharacterSequenceAtIndex:g_maxLength];
        textField.text = [textField.text substringToIndex:rangeIndex.location];
    }
    textFieldOnView.text = textField.text;
    textFieldOntoolbar.text = textField.text;
    callJSFunc("input", [textField.text UTF8String]);
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    cc::EditBox::complete();
    return YES;
}
@end


static ButtonHandler*           btnHandler = nil;
@interface InputBoxPair : NSObject
@property(readwrite) id inputOnView;
@property(readwrite) id inputOnToolbar;
@property(readwrite) id inputDelegate;
@end
@implementation InputBoxPair
- (void)dealloc {
    [super dealloc];
    [_inputOnView release];
    [_inputOnToolbar release];
    [_inputDelegate release];
}
@end

@implementation EditboxManager
{
    //recently there'ill be only 2 elements
    NSMutableDictionary<NSString*, InputBoxPair*>*      textInputDictionnary;
    InputBoxPair*                                       curView;

    cc::events::Resize::Listener  resizeListener;
    cc::events::Touch::Listener  touchListener;
    cc::events::Close::Listener  closeListener;
}
static EditboxManager *instance = nil;

+ (instancetype) sharedInstance {
    static dispatch_once_t pred = 0;
    dispatch_once(&pred, ^{
        instance = [[super allocWithZone:NULL] init];
        if (instance == nil) {
            CC_LOG_ERROR("Editbox manager init failed, plz check if you have enough space left");
        }
    });
    return instance;
}
+ (id)allocWithZone:(struct _NSZone*)zone {
    return [EditboxManager sharedInstance];
}

- (id)copyWithZone:(struct _NSZone*)zone {
    return [EditboxManager sharedInstance];
}

- (void)onOrientationChanged{
    cc::EditBox::complete();
}
- (id)init {
    if (self = [super init]) {
        
        textInputDictionnary = [NSMutableDictionary new];
        if (textInputDictionnary == nil) {
            [self release];
            return nil;
        }
        
        resizeListener.bind([&](int /*width*/, int /*height*/ , uint32_t /*windowId*/) {
                [[EditboxManager sharedInstance] onOrientationChanged];
        });
        //"onTouchStart" is a sub event for TouchEvent, so we can only add listener for this sub event rather than TouchEvent itself.
        touchListener.bind([&](const cc::TouchEvent& event) {
            if(event.type == cc::TouchEvent::Type::BEGAN) {
                cc::EditBox::complete();
            }
        });

        closeListener.bind([&]() {
            [[EditboxManager sharedInstance] dealloc];
        });
    }
    return self;
}
- (void)dealloc {
    [textInputDictionnary release];
    [super dealloc];
}
- (void) setInputWidthOf: (UIView*)toolbar{
    // Auto Layout handles all dynamic screen width sizing and rotation automatically!
}
- (void) addInputAccessoryViewForTextView: (InputBoxPair*)inputbox
                                     with:(const cc::EditBox::ShowInfo*)showInfo{
    CGRect safeView = getSafeAreaRect();
    CustomToolbar* toolbar = [[CustomToolbar alloc]
                          initWithFrame:CGRectMake(0,
                                                   0,
                                                   safeView.size.width,
                                                   80)];
    toolbar.customHeight = 80;
    toolbar.autoresizingMask = UIViewAutoresizingFlexibleHeight; // Ensure iOS respects intrinsic content size change
    [toolbar setBackgroundColor:[UIColor darkGrayColor]];
    
    UITextView* textView = [[UITextView alloc] init];
    textView.textColor = [UIColor blackColor];
    textView.backgroundColor = [UIColor whiteColor];
    textView.font = [UIFont systemFontOfSize:18.0];
    textView.layer.cornerRadius = 5.0;
    textView.clipsToBounds = YES;
    textView.text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    if (@available(iOS 11.0, *)) {
        textView.smartQuotesType = UITextSmartQuotesTypeNo;
        textView.smartDashesType = UITextSmartDashesTypeNo;
        ((UITextView*)[inputbox inputOnView]).smartQuotesType = UITextSmartQuotesTypeNo;
        ((UITextView*)[inputbox inputOnView]).smartDashesType = UITextSmartDashesTypeNo;
    }
    
    // Create a container view to act as B, preventing A from leaking past its margins
    UIView *container = [[UIView alloc] init];
    container.backgroundColor = [UIColor clearColor];
    [container addSubview:textView];
    
    // Constraints inside container:
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [textView.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:15],
        [textView.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [textView.topAnchor constraintEqualToAnchor:container.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];
    
    TextViewDelegate* delegate = [[TextViewDelegate alloc] initWithPairs:[inputbox inputOnView] and:textView];
    inputbox.inputDelegate = delegate;
    textView.delegate = delegate;
    
    if (!btnHandler){
        btnHandler = [[ButtonHandler alloc] init];
    }
    UIButton *confirmBtn = [[UIButton alloc] init];
    [confirmBtn addTarget:btnHandler
                   action:@selector(buttonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
    // 获取多语言支持的文本
    NSString *confirmTitle = getConfirmButtonTitle(showInfo->confirmType);
    if (confirmTitle.length > 0) {
        confirmTitle = [confirmTitle capitalizedString]; // 保证纯英文下首字母大写，对中文无影响
    }
    [confirmBtn setTitle:confirmTitle forState:UIControlStateNormal];
    [confirmBtn setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    [confirmBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateHighlighted];
    
    [toolbar addSubview:container];
    [toolbar addSubview:confirmBtn];
    
    container.translatesAutoresizingMaskIntoConstraints = NO;
    confirmBtn.translatesAutoresizingMaskIntoConstraints = NO;
    
    [NSLayoutConstraint activateConstraints:@[
        // 1. Container B constraints (fully customizable top/bottom margins!)
        [container.leadingAnchor constraintEqualToAnchor:toolbar.safeAreaLayoutGuide.leadingAnchor constant:15],
        [container.trailingAnchor constraintEqualToAnchor:confirmBtn.leadingAnchor constant:-10],
        [container.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:10], // Beautiful 10px top margin!
        [container.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:-10], // Beautiful 10px bottom margin!
        
        // 2. Done button constraints
        [confirmBtn.trailingAnchor constraintEqualToAnchor:toolbar.safeAreaLayoutGuide.trailingAnchor constant:-15],
        [confirmBtn.widthAnchor constraintEqualToConstant:BUTTON_WIDTH],
        [confirmBtn.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
        [confirmBtn.heightAnchor constraintEqualToConstant:34]
    ]];
    
    ((UITextView*)[inputbox inputOnView]).inputAccessoryView = toolbar;
    [inputbox setInputOnToolbar:textView];
    
    [container release];
    [textView release];
    [confirmBtn release];
    [toolbar release];
}
- (void) addInputAccessoryViewForTextField: (InputBoxPair*)inputbox
                                      with: (const cc::EditBox::ShowInfo*)showInfo{
    CGRect safeView = getSafeAreaRect();
    CustomToolbar* toolbar = [[CustomToolbar alloc]
                          initWithFrame:CGRectMake(0,
                                                   0,
                                                   safeView.size.width,
                                                   60)];
    toolbar.customHeight = 60;
    [toolbar setBackgroundColor:[UIColor darkGrayColor]];
    
    UITextField* textField = [[UITextField alloc] init];
    textField.borderStyle = UITextBorderStyleRoundedRect;
    textField.textColor = [UIColor blackColor];
    textField.backgroundColor = [UIColor whiteColor];
    textField.font = [UIFont systemFontOfSize:18.0];
    textField.text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    if (@available(iOS 11.0, *)) {
        textField.smartQuotesType = UITextSmartQuotesTypeNo;
        textField.smartDashesType = UITextSmartDashesTypeNo;
        ((UITextField*)[inputbox inputOnView]).smartQuotesType = UITextSmartQuotesTypeNo;
        ((UITextField*)[inputbox inputOnView]).smartDashesType = UITextSmartDashesTypeNo;
    }
    
    // Create a container view to act as B, preventing A from leaking past its margins
    UIView *container = [[UIView alloc] init];
    container.backgroundColor = [UIColor clearColor];
    [container addSubview:textField];
    
    // Constraints inside container:
    textField.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [textField.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:15],
        [textField.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [textField.topAnchor constraintEqualToAnchor:container.topAnchor],
        [textField.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];
    
    TextFieldDelegate* delegate = [[TextFieldDelegate alloc] initWithPairs:[inputbox inputOnView] and:textField];
    textField.delegate = delegate;
    inputbox.inputDelegate = delegate;
    [textField addTarget:delegate action:@selector(textFieldDidChange:) forControlEvents:UIControlEventEditingChanged];
    
    if (!btnHandler){
        btnHandler = [[ButtonHandler alloc] init];
    }
    UIButton *confirmBtn = [[UIButton alloc] init];
    [confirmBtn addTarget:btnHandler
                   action:@selector(buttonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
    // 获取多语言支持的文本
    NSString *confirmTitle = getConfirmButtonTitle(showInfo->confirmType);
    if (confirmTitle.length > 0) {
        confirmTitle = [confirmTitle capitalizedString]; // 保证纯英文下首字母大写，对中文无影响
    }
    [confirmBtn setTitle:confirmTitle forState:UIControlStateNormal];
    [confirmBtn setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    [confirmBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateHighlighted];
    
    [toolbar addSubview:container];
    [toolbar addSubview:confirmBtn];
    
    container.translatesAutoresizingMaskIntoConstraints = NO;
    confirmBtn.translatesAutoresizingMaskIntoConstraints = NO;
    
    [NSLayoutConstraint activateConstraints:@[
        // 1. Container B constraints (fully customizable top/bottom margins!)
        [container.leadingAnchor constraintEqualToAnchor:toolbar.safeAreaLayoutGuide.leadingAnchor constant:15],
        [container.trailingAnchor constraintEqualToAnchor:confirmBtn.leadingAnchor constant:-10],
        [container.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:13], // Beautiful 13px top margin!
        [container.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:-13], // Beautiful 13px bottom margin!
        
        // 2. Done button constraints
        [confirmBtn.trailingAnchor constraintEqualToAnchor:toolbar.safeAreaLayoutGuide.trailingAnchor constant:-15],
        [confirmBtn.widthAnchor constraintEqualToConstant:BUTTON_WIDTH],
        [confirmBtn.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
        [confirmBtn.heightAnchor constraintEqualToConstant:34]
    ]];
    
    ((UITextField*)[inputbox inputOnView]).inputAccessoryView = toolbar;
    [inputbox setInputOnToolbar:textField];
    
    [container release];
    [textField release];
    [confirmBtn release];
    [toolbar release];
}

- (id) createTextView:    (const cc::EditBox::ShowInfo *)showInfo {
    InputBoxPair* ret;
    // Visible view rect size of phone
    CGRect viewRect = UIApplication.sharedApplication.delegate.window.rootViewController.view.frame;
    
    //TODO: object for key with real hash value
    NSString* inputType = getTextInputType(showInfo);
    
    if ((ret = [textInputDictionnary objectForKey:inputType])) {
        [[ret inputOnView] setFrame:CGRectMake(showInfo->x,
                                 viewRect.size.height - showInfo->y - showInfo->height,
                                 showInfo->width,
                                 showInfo->height)];
        CGRect safeArea = getSafeAreaRect();
        CustomToolbar *toolbar = (CustomToolbar *)[[ret inputOnView] inputAccessoryView];
        [toolbar setFrame:CGRectMake(0, 0, safeArea.size.width, toolbar.customHeight)];
        [self setInputWidthOf:[[ret inputOnView] inputAccessoryView] ];
        
        // Dynamically update confirm button title when cached view is reused
        NSString *confirmTitle = getConfirmButtonTitle(showInfo->confirmType);
        if (confirmTitle.length > 0) {
            confirmTitle = [confirmTitle capitalizedString];
        }
        for (UIView *subview in toolbar.subviews) {
            if ([subview isKindOfClass:[UIButton class]]) {
                [(UIButton *)subview setTitle:confirmTitle forState:UIControlStateNormal];
                break;
            }
        }
    } else {
        ret = [[InputBoxPair alloc] init];
        [ret setInputOnView:[[UITextView alloc]
               initWithFrame:CGRectMake(showInfo->x,
                                        viewRect.size.height - showInfo->y - showInfo->height,
                                        showInfo->width,
                                        showInfo->height)]];
        [textInputDictionnary setValue:ret forKey:inputType];
        [self addInputAccessoryViewForTextView:ret with:showInfo];
    }
    ((UITextView*)[ret inputOnToolbar]).text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    ((UITextView*)[ret inputOnView]).text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    
    // Auto-calculate initial height based on initial text content
    CustomToolbar *toolbar = (CustomToolbar *)[[ret inputOnView] inputAccessoryView];
    UITextView *textView = (UITextView*)[ret inputOnToolbar];
    CGRect safeArea = getSafeAreaRect();
    
    CGFloat minHeight = 80.0;
    CGFloat maxHeight = 180.0;
    
    // Calculate target width of textView based on constraints:
    // toolbar width = safeArea.size.width
    // container leading = 15, trailing to btn = -10, btn width = 60, btn trailing = -15 -> container width = toolbar width - 100
    // textView leading to container = 15, trailing = 0 -> textView width = container width - 15 = toolbar width - 115
    CGFloat targetWidth = safeArea.size.width - 115.0;
    
    CGSize sizeToFit = [textView sizeThatFits:CGSizeMake(targetWidth, MAXFLOAT)];
    CGFloat targetHeight = sizeToFit.height + 20.0;
    
    if (targetHeight < minHeight) {
        targetHeight = minHeight;
    } else if (targetHeight > maxHeight) {
        targetHeight = maxHeight;
    }
    
    if (fabs(toolbar.customHeight - targetHeight) > 1.0) {
        toolbar.customHeight = targetHeight;
        [toolbar invalidateIntrinsicContentSize];
    }
    
    return ret;
}
- (id) createTextField:    (const cc::EditBox::ShowInfo*)showInfo {
    InputBoxPair* ret;
    CGRect viewRect = UIApplication.sharedApplication.delegate.window.rootViewController.view.frame;
    
    //TODO: object for key with real hash value
    NSString* inputType = getTextInputType(showInfo);
    
    if ((ret = [textInputDictionnary objectForKey:inputType])) {
        [[ret inputOnView] setFrame:CGRectMake(showInfo->x,
                                 viewRect.size.height - showInfo->y - showInfo->height,
                                 showInfo->width,
                                 showInfo->height)];
        CGRect safeArea = getSafeAreaRect();
        CustomToolbar *toolbar = (CustomToolbar *)[[ret inputOnView] inputAccessoryView];
        [toolbar setFrame:CGRectMake(0, 0, safeArea.size.width, toolbar.customHeight)];
        [self setInputWidthOf:[[ret inputOnView] inputAccessoryView] ];
        
        // Dynamically update confirm button title when cached view is reused
        NSString *confirmTitle = getConfirmButtonTitle(showInfo->confirmType);
        if (confirmTitle.length > 0) {
            confirmTitle = [confirmTitle capitalizedString];
        }
        for (UIView *subview in toolbar.subviews) {
            if ([subview isKindOfClass:[UIButton class]]) {
                [(UIButton *)subview setTitle:confirmTitle forState:UIControlStateNormal];
                break;
            }
        }
    } else {
        ret = [[InputBoxPair alloc] init];
        [ret setInputOnView:[[UITextField alloc]
                initWithFrame:CGRectMake(showInfo->x,
                                         viewRect.size.height - showInfo->y - showInfo->height,
                                         showInfo->width,
                                         showInfo->height)]];
        [textInputDictionnary setValue:ret forKey:inputType];
        [self addInputAccessoryViewForTextField:ret with:showInfo];
    }
    ((UITextField*)[ret inputOnToolbar]).text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    ((UITextField*)[ret inputOnView]).text = [NSString stringWithUTF8String:showInfo->defaultValue.c_str()];
    setTextFieldReturnType((UITextField*)[ret inputOnToolbar], showInfo->confirmType);
    setTextFieldReturnType((UITextField*)[ret inputOnView], showInfo->confirmType);
    setTextFieldKeyboardType((UITextField*)[ret inputOnToolbar], showInfo->inputType);
    setTextFieldKeyboardType((UITextField*)[ret inputOnView], showInfo->inputType);
    return ret;
}

//TODO: show inputbox with width modified.
- (void) show: (const cc::EditBox::ShowInfo*)showInfo {
    g_maxLength = showInfo->maxLength;
    g_isMultiline = showInfo->isMultiline;
    g_confirmHold = showInfo->confirmHold;
    
    if (g_isMultiline) {
        curView = [self createTextView:showInfo];
    } else {
        curView = [self createTextField:showInfo];
    }
    [[curView inputOnView] setHidden:INPUTBOX_HIDDEN];
    UIView *view = UIApplication.sharedApplication.delegate.window.rootViewController.view;
    
    [view addSubview:[curView inputOnView]];
    [[curView inputOnView] becomeFirstResponder];
     dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
         if(![[curView inputOnToolbar] becomeFirstResponder]) {
             CC_LOG_ERROR("inputOnToolbar becomeFirstResponder error!");
         }
     });
}
- (void) hide {
   if ([[curView inputOnToolbar] isFirstResponder]) {
       [[curView inputOnToolbar] resignFirstResponder];
   }
   if ([[curView inputOnView] isFirstResponder]) {
       [[curView inputOnView] resignFirstResponder];
   }
   [[curView inputOnView] removeFromSuperview];
}

- (InputBoxPair*) getCurrentViewInUse {
    return curView;
}
- (NSString*) getCurrentText {
    if (g_isMultiline)
        return [(UITextView*)[curView inputOnToolbar] text];
    return [(UITextField*)[curView inputOnToolbar] text];
}


@end
@implementation ButtonHandler
- (IBAction)buttonTapped:(UIButton *)button {
    const ccstd::string text([[[EditboxManager sharedInstance]getCurrentText] UTF8String]);
    callJSFunc("confirm", text);
    if (!g_confirmHold)
        cc::EditBox::complete();
}
@end
/*************************************************************************
 Implementation of EditBox.
 ************************************************************************/

// MARK: EditBox

namespace cc{
bool EditBox::_isShown = false;
void EditBox::show(const cc::EditBox::ShowInfo &showInfo) {
    [[EditboxManager sharedInstance] show:&showInfo];
    EditBox::_isShown = true;
}

void EditBox::hide() {
    [[EditboxManager sharedInstance] hide];
    EditBox::_isShown = false;
}

bool EditBox::complete() {
    if(!EditBox::_isShown)
        return false;
    NSString *text = [[EditboxManager sharedInstance] getCurrentText];
    callJSFunc("complete", [text UTF8String]);
    EditBox::hide();

    return true;
}
} // namespace cc
