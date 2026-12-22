// Run from blades_ui with the command in README.md. Use an isolated root so
// the test can never replace the player's installed files.
#import "xenia/app/theme_files_mac.h"

#include <cassert>

int main() {
  @autoreleasepool {
    NSString* root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XeniaThemeFiles* store = [[XeniaThemeFiles alloc] initWithStorageRoot:root];
    NSMutableDictionary* request = [@{
      @"file" : @"test.macxenostheme",
      @"name" : @"Test",
      @"release" : @"1.0.0",
      @"text" : @"{\"name\":\"Test\",\"version\":1}"
    } mutableCopy];
    auto send = [&](NSString* action) {
      request[@"action"] = action;
      return [store performRequest:request];
    };
    assert([send(@"list") count] == 0);
    assert(send(@"create"));
    assert(!send(@"create"));
    assert([send(@"read") isEqual:request[@"text"]]);
    assert([send(@"list") count] == 1);
    request[@"text"] = @"{\"name\":\"Test\",\"version\":1,\"release\":\"1.1.0\"}";
    assert(send(@"replace"));
    assert(!send(@"remove") && !send(@"replace"));
    request[@"release"] = @"1.1.0";
    assert(send(@"remove"));
    request[@"file"] = @"../bad.macxenostheme";
    assert(!send(@"create"));
    request[@"file"] = @".hidden.macxenostheme";
    assert(!send(@"create"));
    request[@"file"] = @"bad.macxenostheme";
    NSFileManager* fm = NSFileManager.defaultManager;
    assert([fm
        createSymbolicLinkAtPath:[root stringByAppendingPathComponent:@"themes/bad.macxenostheme"]
             withDestinationPath:@"/dev/null"
                           error:nil]);
    assert(!send(@"read") && !send(@"create") && !send(@"remove"));
    assert([fm removeItemAtPath:root error:nil]);
  }
}
