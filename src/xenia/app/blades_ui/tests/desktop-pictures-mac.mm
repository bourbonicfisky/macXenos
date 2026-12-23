// Run from blades_ui with the command in README.md. The archives are built
// here and unpacked into an isolated root: nothing is downloaded, and the
// player's own pictures are never touched.
#import "xenia/app/desktop_pictures_mac.h"

#import <AppKit/AppKit.h>

#include "xenia/app/theme_cache.h"

#include <cassert>

static void WriteJpeg(NSString* path, int width, int height) {
  NSBitmapImageRep* image = [[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:nullptr pixelsWide:width pixelsHigh:height bitsPerSample:8
      samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
      bytesPerRow:0 bitsPerPixel:0];
  assert([[image representationUsingType:NSBitmapImageFileTypeJPEG properties:@{}]
      writeToFile:path atomically:YES]);
}

static NSString* Zip(NSString* folder) {
  NSString* zip = [folder stringByAppendingString:@".zip"];
  NSTask* task = [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/usr/bin/ditto"]
      arguments:@[ @"-c", @"-k", @"--keepParent", folder, zip ] error:nil terminationHandler:nil];
  [task waitUntilExit];
  assert(task.terminationStatus == 0);
  return zip;
}

int main() {
  @autoreleasepool {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* temp = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* root = [temp stringByAppendingPathComponent:@"root"];
    XeniaDesktopPictures* store = [[XeniaDesktopPictures alloc] initWithStorageRoot:root];
    assert([store installed].count == 0);

    NSString* one = [temp stringByAppendingPathComponent:@"one"];
    [fm createDirectoryAtPath:one withIntermediateDirectories:YES attributes:nil error:nil];
    WriteJpeg([one stringByAppendingPathComponent:@"Zebra.jpg"], 5120, 3200);
    NSString* zip = Zip(one);
    // Only plain names, never a path.
    assert(![store installPicture:@"../zebra" fromZip:zip]);
    assert(![store installPicture:@"set-9" fromZip:zip]);
    assert([store installPicture:@"zebra" fromZip:zip]);
    assert([[store installed] isEqual:@[ @"zebra" ]]);
    const xe::app::ThemeCache cache(root.fileSystemRepresentation);
    NSData* data = [NSData dataWithContentsOfFile:
        @(cache.FileForUrl("desktop-pictures/zebra.jpg").c_str())];
    NSBitmapImageRep* image = [NSBitmapImageRep imageRepWithData:data];
    assert(image.pixelsWide == 3840 && image.pixelsHigh == 2400);
    assert(cache.FileForUrl("desktop-pictures/../zebra.jpg").empty());
    assert(cache.Url("desktop-pictures", "tahoe").empty());

    // The abstracts come together, whichever one was asked for.
    NSString* set = [temp stringByAppendingPathComponent:@"Abstract 5k"];
    [fm createDirectoryAtPath:set withIntermediateDirectories:YES attributes:nil error:nil];
    WriteJpeg([set stringByAppendingPathComponent:@"Abstract 1.jpg"], 64, 40);
    WriteJpeg([set stringByAppendingPathComponent:@"Abstract 3.jpg"], 64, 40);
    WriteJpeg([set stringByAppendingPathComponent:@"Other.jpg"], 64, 40);
    zip = Zip(set);
    assert([store installPicture:@"abstract-3" fromZip:zip]);
    assert([store installed].count == 3);
    assert(![store installPicture:@"abstract-2" fromZip:zip]);

    // Something that is not a picture, or not a zip, installs nothing.
    NSString* bad = [temp stringByAppendingPathComponent:@"bad"];
    [fm createDirectoryAtPath:bad withIntermediateDirectories:YES attributes:nil error:nil];
    [@"not a picture" writeToFile:[bad stringByAppendingPathComponent:@"Rocks.jpg"]
                       atomically:YES encoding:NSUTF8StringEncoding error:nil];
    assert(![store installPicture:@"rocks" fromZip:Zip(bad)]);
    assert(![store installPicture:@"rocks" fromZip:[bad stringByAppendingPathComponent:@"Rocks.jpg"]]);
    assert([store installed].count == 3);

    [fm removeItemAtPath:temp error:nil];
    puts("ok: desktop pictures");
  }
}
