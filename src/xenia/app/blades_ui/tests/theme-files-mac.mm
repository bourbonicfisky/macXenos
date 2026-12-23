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
    // Signed by the project's key; one letter more, or no signature, is not.
    request[@"text"] = @"macXenos theme signing test";
    request[@"signature"] = @"argvb8URP6C+BfcoHtOTDjigrHQ5suOUqmFsGQI8fWyXSOR5IqOiUr5wkSLmspzEHELss5P+7XXvlAWRRU4z3Q==";
    assert([send(@"verify") isEqual:@YES]);
    request[@"text"] = @"macXenos theme signing test!";
    assert([send(@"verify") isEqual:@NO]);
    request[@"signature"] = @"development";
    assert([send(@"verify") isEqual:@NO]);
    request[@"text"] = @"{\"name\":\"Test\",\"version\":2}";
    request[@"file"] = @"two.macxenostheme";
    request[@"release"] = @"1.0.0";
    assert(send(@"create") && send(@"remove"));
    request[@"text"] = @"{\"name\":\"Test\",\"version\":3}";
    assert(!send(@"create"));
    request[@"text"] = @"{\"name\":\"Test\",\"version\":1}";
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
