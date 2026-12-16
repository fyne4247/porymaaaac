// A minimal macOS AU host. Register the exact build in this process only,
// so these tests need neither a DAW nor a copy in Library/Audio/Plug-Ins.
#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AUCocoaUIView.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <cstdlib>

static void check(bool condition, const char *what) {
    if (!condition) {
        std::fprintf(stderr, "FAILED: %s\n", what);
        std::exit(1);
    }
}

static void ok(OSStatus status, const char *what) {
    if (status != noErr) {
        std::fprintf(stderr, "FAILED: %s (OSStatus %d)\n", what, int(status));
        std::exit(1);
    }
}

static AudioComponent openComponent(NSString *path) {
    const AudioComponentDescription desc{kAudioUnitType_MusicDevice, 'Pory', 'Fyne', 0, 0};
    if (!path) return AudioComponentFindNext(nullptr, &desc);
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    CFBundleRef bundle = CFBundleCreate(nullptr, (__bridge CFURLRef)url);
    check(bundle && CFBundleLoadExecutable(bundle), "load component");
    NSDictionary *metadata = (__bridge NSDictionary *)CFBundleGetInfoDictionary(bundle);
    NSDictionary *entry = metadata[@"AudioComponents"][0];
    check([entry[@"type"] isEqual:@"aumu"] && [entry[@"subtype"] isEqual:@"Pory"] &&
          [entry[@"manufacturer"] isEqual:@"Fyne"], "component identifiers");
    auto factory = reinterpret_cast<AudioComponentFactoryFunction>(
        CFBundleGetFunctionPointerForName(bundle, (__bridge CFStringRef)entry[@"factoryFunction"]));
    check(factory, "find factory");
    return AudioComponentRegister(&desc, (__bridge CFStringRef)entry[@"name"],
                                  [entry[@"version"] unsignedIntValue], factory);
}

static NSDictionary *save(AudioUnit unit) {
    CFPropertyListRef state = nullptr;
    UInt32 size = sizeof(state);
    ok(AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                            &state, &size), "save project");
    return CFBridgingRelease(state);
}

static OSStatus restore(AudioUnit unit, NSDictionary *state) {
    CFPropertyListRef value = (__bridge CFPropertyListRef)state;
    return AudioUnitSetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global,
                                0, &value, sizeof(value));
}

struct Host {
    AudioUnit unit = nullptr;
    AudioTimeStamp time{};
    std::array<float, 512> left{}, right{};

    explicit Host(AudioComponent component, double rate) {
        ok(AudioComponentInstanceNew(component, &unit), "create instrument");
        ok(AudioUnitSetProperty(unit, kAudioUnitProperty_SampleRate, kAudioUnitScope_Output,
                                0, &rate, sizeof(rate)), "set sample rate");
        time.mFlags = kAudioTimeStampSampleTimeValid;

        // Keep the tests deterministic even beside a developer's poryaaaa.cfg.
        // Leave an unconfigured instance alone to test first launch.
        NSMutableDictionary *preset = [save(unit) mutableCopy];
        NSData *state = preset[@"PoryaaaaState"];
        check([state isKindOfClass:NSData.class] && state.length >= 22, "initial AU state");
        const uint8_t preview[] = {0,0,0,0, 0,0,0,0, 0,12,127,0,5,0,0,0};
        if (std::memcmp(state.bytes, preview, sizeof(preview))) {
            preset[@"PoryaaaaState"] = [NSData dataWithBytes:preview length:sizeof(preview)];
            ok(restore(unit, preset), "select empty project in test instance");
        }
    }
    ~Host() { close(); }

    void close() {
        if (!unit) return;
        ok(AudioUnitUninitialize(unit), "uninitialize");
        ok(AudioComponentInstanceDispose(unit), "dispose instrument");
        unit = nullptr;
    }

    void note(UInt32 status, UInt32 a, UInt32 b, UInt32 offset = 0) {
        ok(MusicDeviceMIDIEvent(unit, status, a, b, offset), "send MIDI");
    }

    float render(UInt32 frames = 512, AudioUnitRenderActionFlags flags = 0) {
        struct { UInt32 count; AudioBuffer channels[2]; } buffers{
            2, {{1, UInt32(sizeof(left)), left.data()}, {1, UInt32(sizeof(right)), right.data()}}};
        left.fill(NAN);
        right.fill(NAN);
        ok(AudioUnitRender(unit, &flags, &time, 0, frames,
                           reinterpret_cast<AudioBufferList *>(&buffers)), "render stereo");
        time.mSampleTime += frames;
        float peak = 0;
        for (UInt32 i = 0; i < frames; ++i) {
            check(std::isfinite(left[i]) && std::isfinite(right[i]), "finite stereo output");
            peak = std::max({peak, std::abs(left[i]), std::abs(right[i])});
        }
        return peak;
    }

    float play(int blocks) {
        float peak = 0;
        for (int i = 0; i < blocks; ++i) peak = std::max(peak, render());
        return peak;
    }
};

static void testSound(AudioComponent component, double rate) {
    Host host(component, rate);
    ok(AudioUnitInitialize(host.unit), "initialize");
    host.play(4);
    const float idle = host.render(127);
    host.note(0x90, 69, 100, 250);
    host.render(512, kAudioOfflineUnitRenderAction_Render);
    for (int i = 0; i < 250; ++i)
        check(std::abs(host.left[i]) <= idle + .0001f, "respect note offset");
    const float peak = host.play(20);
    host.note(0x80, 69, 0);
    host.play(100);
    float tail = host.render();
    std::printf("%.0f Hz: idle %.5f, note %.5f, released %.5f\n", rate, idle, peak, tail);
    check(peak > .001f && tail < peak * .02f, "note on/off without program change");
    host.note(0x91, 65, 100);
    ok(AudioUnitReset(host.unit, kAudioUnitScope_Global, 0), "reset");
    check(host.play(8) < peak * .02f, "reset drops queued notes");
}

static void testHostCallbacks(AudioComponent component) {
    struct Transport {
        double bpm = 110;
        bool playing = true, readTempo = false, readState = false;
    } transport;
    Host host(component, 48000);
    HostCallbackInfo callbacks{};
    callbacks.hostUserData = &transport;
    callbacks.beatAndTempoProc = [](void *ctx, Float64 *beat, Float64 *tempo) -> OSStatus {
        if (beat) *beat = 0;
        if (tempo) *tempo = static_cast<Transport *>(ctx)->bpm;
        static_cast<Transport *>(ctx)->readTempo = (tempo != nullptr);
        return noErr;
    };
    callbacks.transportStateProc2 = [](void *ctx, Boolean *playing, Boolean *, Boolean *,
                                      Float64 *, Boolean *, Float64 *, Float64 *) -> OSStatus {
        auto *transport = static_cast<Transport *>(ctx);
        if (playing) *playing = transport->playing;
        transport->readState = (playing != nullptr);
        return noErr;
    };
    ok(AudioUnitSetProperty(host.unit, kAudioUnitProperty_HostCallbacks, kAudioUnitScope_Global,
                            0, &callbacks, sizeof(callbacks)), "set tempo and transport callbacks");
    ok(AudioUnitInitialize(host.unit), "initialize with host callbacks");
    NoteInstanceID id{};
    MusicDeviceNoteParams note{2, 60.f, 108.f, {}};
    ok(MusicDeviceStartNote(host.unit, kMusicNoteEvent_UseGroupInstrument, 2, &id, 64, &note),
       "start AU note");
    check(host.play(12) > .001f, "AU note sounds during playback");
    check(transport.readTempo && transport.readState, "query host tempo and play state");
    transport.bpm = 148;
    transport.readTempo = false;
    host.render(64);
    check(transport.readTempo, "reread tempo after change");
    transport.playing = transport.readState = false;
    ok(MusicDeviceStopNote(host.unit, 2, id, 0), "stop AU note");
    host.play(40);
    check(transport.readState && host.render() < .001f, "release after transport stops");
    std::puts("Host tempo, transport, and AU note calls passed");
}

// Build a real sample-free project, then move its state between two AUs.
// Use a second program so this cannot pass just by playing the preview.
static void testState(AudioComponent component) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *dir = [root stringByAppendingPathComponent:@"sound/voicegroups"];
    check([files createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil],
          "create temporary voicegroup directory");
    NSString *voices = @"voice_square_1 60, 0, 0, 1, 0, 2, 8, 1\n"
                        "voice_square_2 60, 0, 2, 0, 2, 8, 1\n";
    check([voices writeToFile:[dir stringByAppendingPathComponent:@"test.inc"]
                   atomically:YES encoding:NSUTF8StringEncoding error:nil], "write test bank");

    Host a(component, 48000), b(component, 48000);
    ok(AudioUnitInitialize(a.unit), "initialize first track");
    NSDictionary *original = save(a.unit);
    NSMutableDictionary *preset = [original mutableCopy];
    NSMutableData *state = [NSMutableData data];
    for (NSString *field in @[root, @"test"]) {
        NSData *bytes = [field dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t length = uint32_t(bytes.length);
        [state appendBytes:&length length:sizeof(length)];
        [state appendData:bytes];
    }
    // Reverb, engine and song volume, reserved, polyphony, and opt-in flags.
    const uint8_t options[] = {20, 12, 100, 0, 9, 1, 1, 1};
    [state appendBytes:options length:sizeof(options)];
    const float mixRate = 21024;
    [state appendBytes:&mixRate length:sizeof(mixRate)];
    const uint8_t mode[] = {2, 1};
    [state appendBytes:mode length:sizeof(mode)];
    preset[@"PoryaaaaState"] = state;
    ok(restore(a.unit, preset), "restore on initialized AU");
    check([save(a.unit)[@"PoryaaaaState"] isEqual:state], "restore all project options");
    ok(restore(b.unit, save(a.unit)), "recall on new AU before initialization");
    ok(AudioUnitInitialize(b.unit), "initialize second track");
    ok(restore(a.unit, original), "return first track to preview");
    for (Host *track : {&a, &b}) {
        track->note(0xC3, 1, 0);
        track->note(0x93, 60, 100);
        track->note(0xE3, 0, 70, 128);
        track->note(0xB3, 7, 100, 64);
    }
    check(a.play(12) < .001f, "preview has no program 1");
    check(b.play(12) > .001f, "program change on channel 4 in recalled bank");
    preset[@"PoryaaaaState"] = [state subdataWithRange:NSMakeRange(0, 6)];
    check(restore(b.unit, preset) != noErr, "reject truncated settings");
    check([save(b.unit)[@"PoryaaaaState"] isEqual:state], "retain settings on invalid restore");
    preset[@"PoryaaaaState"] = state;
    preset[@kAUPresetDataKey] = [NSData dataWithBytes:"X" length:1];
    check(restore(b.unit, preset) != noErr, "reject unexpected AU parameter data");
    ok(restore(b.unit, original), "replace active voicegroup");
    b.note(0x90, 60, 100);
    check(b.play(12) > .001f, "play preview again after restore");
    check([files removeItemAtPath:root error:nil], "remove temporary test files");
    std::puts("Project recall, independent tracks, and program changes passed");
}

static void testEditor(AudioComponent component) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    Host host(component, 48000);
    ok(AudioUnitInitialize(host.unit), "initialize editor test");
    AudioUnitCocoaViewInfo info{};
    UInt32 size = sizeof(info);
    ok(AudioUnitGetProperty(host.unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global,
                            0, &info, &size), "get Cocoa editor");
    NSURL *url = CFBridgingRelease(info.mCocoaAUViewBundleLocation);
    NSString *className = CFBridgingRelease(info.mCocoaAUViewClass[0]);
    NSBundle *bundle = [NSBundle bundleWithURL:url];
    check([bundle load], "load Cocoa view bundle");
    id<AUCocoaUIBase> factory = [[[bundle classNamed:className] alloc] init];
    check(factory && [factory interfaceVersion] == 0, "Cocoa view factory");
    for (int i = 0; i < 2; ++i) {
        @autoreleasepool {
            NSView *view = [factory uiViewForAudioUnit:host.unit withSize:NSZeroSize];
            check(view && view.subviews.count && view.frame.size.width > 0, "open editor");
            NSWindow *window = [[NSWindow alloc] initWithContentRect:view.frame
                styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            window.releasedWhenClosed = NO;
            window.alphaValue = 0;
            window.contentView = view;
            [window orderBack:nil];
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
            std::printf("Cocoa editor %d: %.0f x %.0f points at %.0fx\n", i + 1,
                        view.frame.size.width, view.frame.size.height, window.backingScaleFactor);
            if (i == 1) {
                // A host can dispose of the unit before releasing its view.
                host.close();
                [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
            [window orderOut:nil];
            window.contentView = nil;
            [window close];
        }
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        const bool editor = argc > 1 && [@(argv[argc - 1]) isEqual:@"--editor"];
        check(argc <= 2 + int(editor), "usage: poryaaaa_au_tests [component path] [--editor]");
        AudioComponent component = openComponent(argc > 1 + int(editor) ? @(argv[1]) : nil);
        check(component, "find component");
        for (double rate : {44100., 48000., 96000., 192000.}) testSound(component, rate);
        testHostCallbacks(component);
        testState(component);
        if (editor) testEditor(component);
        std::puts("Poryaaaa AU tests passed");
    }
}
