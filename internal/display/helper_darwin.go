package display

// #cgo LDFLAGS: -framework CoreGraphics -framework CoreFoundation
// #include <CoreGraphics/CoreGraphics.h>
//
// static CFArrayRef allModes(CGDirectDisplayID display) {
// 	const void *key = kCGDisplayShowDuplicateLowResolutionModes, *value = kCFBooleanTrue;
// 	CFDictionaryRef options = CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
// 	return CGDisplayCopyAllDisplayModes(display, options);
// }
//
// static CGDisplayModeRef modeAt(CFArrayRef modes, CFIndex index) {
// 	return (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, index);
// }
//
// static CGError setMode(CGDirectDisplayID display, CGDisplayModeRef mode) {
// 	CGDisplayConfigRef change;
// 	CGError error = CGBeginDisplayConfiguration(&change);
// 	if (error != kCGErrorSuccess) return error;
// 	CGConfigureDisplayWithDisplayMode(change, display, mode, NULL);
// 	return CGCompleteDisplayConfiguration(change, kCGConfigureForSession);
// }
import "C"

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"math"
	"os"
	"os/exec"
	"slices"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

// The vendor of the display that github.com/gustaferiksson/minidisplay creates.
const miniDisplay = 0x4D44

var virtualSizes = []Size{{2560, 1440, false}, {1920, 1080, true}, {1600, 900, true}, {1280, 720, true}}

func Help(uid int, kind, wanted string) error {
	if err := desktop.BecomeUser(uid); err != nil {
		return err
	}

	// Asked for by name, because after a refused size MiniDisplay's display is gone and the main one is another.
	if kind == virtualDisplay {
		return restartMiniDisplay(uid, wanted)
	}

	display := C.CGMainDisplayID()
	mode := C.CGDisplayCopyDisplayMode(display)
	if mode == 0 {
		return errors.New("this Mac has no display")
	}

	current := sizeOf(mode)
	isVirtual := C.CGDisplayVendorNumber(display) == miniDisplay

	modes := map[Size]C.CGDisplayModeRef{}
	all := C.allModes(display)
	for i := range C.CFArrayGetCount(all) {
		mode := C.modeAt(all, i)
		size := sizeOf(mode)
		stretch := float64(size.Width*current.Height) / float64(size.Height*current.Width)
		if !C.CGDisplayModeIsUsableForDesktopGUI(mode) || size.Height < minHeight || math.Abs(stretch-1) > 0.01 {
			continue
		}
		if known := modes[size]; known == 0 || C.CGDisplayModeGetRefreshRate(mode) > C.CGDisplayModeGetRefreshRate(known) {
			modes[size] = mode
		}
	}

	if wanted == "" {
		sizes := virtualSizes
		if !isVirtual {
			sizes = slices.Collect(maps.Keys(modes))
		}
		return json.NewEncoder(os.Stdout).Encode(State{Size: current, Virtual: isVirtual, Sizes: choices(current, sizes)})
	}

	for size, mode := range modes {
		if size.String() != wanted {
			continue
		}
		if code := C.setMode(display, mode); code != C.kCGErrorSuccess {
			return fmt.Errorf("macOS refused %s (%d)", wanted, code)
		}
		return nil
	}
	return fmt.Errorf("this display has no %s", wanted)
}

func sizeOf(mode C.CGDisplayModeRef) Size {
	width := int(C.CGDisplayModeGetWidth(mode))
	return Size{Width: width, Height: int(C.CGDisplayModeGetHeight(mode)), Retina: int(C.CGDisplayModeGetPixelWidth(mode)) > width}
}

func restartMiniDisplay(uid int, size string) error {
	if out, err := exec.Command("/usr/bin/defaults", "write", "minidisplay", "resolution", size).CombinedOutput(); err != nil {
		return fmt.Errorf("saving the resolution: %w: %s", err, out)
	}

	// Homebrew 7 renamed its services, and one started before that keeps the old name.
	var err error
	for _, service := range []string{"sh.brew.minidisplay", "homebrew.mxcl.minidisplay"} {
		var out []byte
		out, err = exec.Command("/bin/launchctl", "kickstart", "-k", fmt.Sprintf("gui/%d/%s", uid, service)).CombinedOutput()
		if err == nil {
			return nil
		}
		err = fmt.Errorf("restarting MiniDisplay: %w: %s", err, out)
	}
	return err
}
