#ifndef private_header_h
#define private_header_h

#import <ApplicationServices/ApplicationServices.h>

// Potential alternative 1?
// func allWindowsOnCurrentMacOsSpace() {
//     let options = CGWindowListOption(arrayLiteral: .excludeDesktopElements, .optionOnScreenOnly)
//     let windowsListInfo = CGWindowListCopyWindowInfo(options, CGWindowID(0))
//     let infoList = windowsListInfo as! [[String:Any]]
//     let windows = infoList.filter { $0["kCGWindowLayer"] as! Int == 0 }
//     print(windows.count)
//     for window in windows {
//             print(window)
//             print("Name: \(window["kCGWindowOwnerName"].unsafelyUnwrapped)")
//             print("PID: \(window["kCGWindowOwnerPID"].unsafelyUnwrapped)")
//             print("window ID: \(window["kCGWindowNumber"])")
//             print("---")
//     }
// }
//
// Alternative 2:
// @_silgen_name("_AXUIElementGetWindow")
// @discardableResult
// func _AXUIElementGetWindow(_ axUiElement: AXUIElement, _ id: inout CGWindowID) -> AXError
AXError _AXUIElementGetWindow(AXUIElementRef element, uint32_t *identifier);
/// Remote token: pid (4 bytes), 0 (4 bytes), 0x636f636f (4 bytes), AX element id (8 bytes).
/// Gives access to windows on Spaces that aren't visible, which kAXWindowsAttribute doesn't return
AXUIElementRef _AXUIElementCreateWithRemoteToken(CFDataRef token) CF_RETURNS_RETAINED;

// SkyLight (CGS) read-only Spaces API. Works with SIP enabled
typedef int CGSConnectionID;
typedef uint64_t CGSSpaceID;
CGSConnectionID CGSMainConnectionID(void);
CGSSpaceID CGSGetActiveSpace(CGSConnectionID cid);
/// Array of dictionaries, one per display: "Display Identifier", "Current Space", "Spaces"
CFArrayRef CGSCopyManagedDisplaySpaces(CGSConnectionID cid) CF_RETURNS_RETAINED;
/// mask: 0x7 = all spaces
CFArrayRef CGSCopySpacesForWindows(CGSConnectionID cid, int mask, CFArrayRef windowIds) CF_RETURNS_RETAINED;

#endif
