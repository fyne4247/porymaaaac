// AUv2 music device and Cocoa editor for the statically linked instrument.
#import <AudioUnit/AUCocoaUIView.h>
#import <Cocoa/Cocoa.h>

#include <AudioUnitSDK/MusicDeviceBase.h>
#include <clap/clap.h>
#include "AUHost.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>

@interface PoryaaaaAUViewFactory : NSObject <AUCocoaUIBase>
@end

namespace {

// The Cocoa factory and the audio unit live in the same bundle. Ask the unit
// for an editor rather than keeping a global map from AudioUnit to plug-in.
constexpr AudioUnitPropertyID kCreateEditor = 'PryV';
constexpr AudioUnitScope globalScope = kAudioUnitScope_Global;

// Only control operations (activation, state restore, Reload) may wait for
// an in-flight block. The render callback never waits for file I/O.
class RenderGate {
    std::atomic_flag busy = ATOMIC_FLAG_INIT;
public:
    bool try_lock() { return !busy.test_and_set(std::memory_order_acquire); }
    void unlock() { busy.clear(std::memory_order_release); }
    void lock() { while (!try_lock()) std::this_thread::yield(); }
};

// A Cocoa view can outlive the AU that created it. Keep the plug-in and its
// host callbacks alive until the view has stopped its timer and detached.
struct Instrument {
    ausdk::AUBase *owner;
    clap_host_t host{};
    const clap_plugin_t *plugin = nullptr;
    const clap_plugin_gui_t *gui = nullptr;
    const clap_plugin_state_t *state = nullptr;
    bool editorOpen = false;
    bool active = false;
    double rate = 0;
    UInt32 maxFrames = 0;
    ausdk::AUMutex editorMutex;
    RenderGate gate;

    static Instrument &fromHost(const clap_host_t *host) {
        return *static_cast<Instrument *>(host->host_data);
    }

    explicit Instrument(ausdk::AUBase *unit) : owner(unit) {
        // Initialize the linked entry once, with the actual .component path
        // so poryaaaa.cfg is found alongside it, even in a hosting service.
        static const bool initialized = clap_entry.init(
            [NSBundle bundleForClass:PoryaaaaAUViewFactory.class].bundlePath.fileSystemRepresentation);
        if (!initialized) ausdk::Throw(kAudioUnitErr_FailedInitialization);

        host.clap_version = CLAP_VERSION;
        host.host_data = this;
        host.name = "Poryaaaa AU";
        host.vendor = "Fyne";
        host.version = "0.1.0";
        host.get_extension = [](const clap_host_t *, const char *id) -> const void * {
            static const clap_host_state_t callbacks = {[](const clap_host_t *host) {
                if (auto *au = fromHost(host).owner)
                    au->PropertyChanged(kAudioUnitProperty_ClassInfo, globalScope, 0);
            }};
            return std::strcmp(id, CLAP_EXT_STATE) == 0 ? &callbacks : nullptr;
        };
        host.request_restart = [](const clap_host_t *host) {
            // The instrument makes this request synchronously from Reload
            // on the editor thread. Do not tear down the Cocoa view.
            auto &inst = fromHost(host);
            std::lock_guard lock(inst.gate);
            if (inst.active) {
                inst.stop();
                inst.start();
            }
        };
        host.request_process = host.request_callback = [](const clap_host_t *) {};

        const auto *factory = static_cast<const clap_plugin_factory_t *>(
            clap_entry.get_factory(CLAP_PLUGIN_FACTORY_ID));
        const auto *desc = factory->get_plugin_descriptor(factory, 0);
        plugin = factory->create_plugin(factory, &host, desc->id);
        if (!plugin || !plugin->init(plugin)) {
            if (plugin) plugin->destroy(plugin);
            ausdk::Throw(kAudioUnitErr_FailedInitialization);
        }
        gui = static_cast<const clap_plugin_gui_t *>(plugin->get_extension(plugin, CLAP_EXT_GUI));
        state = static_cast<const clap_plugin_state_t *>(plugin->get_extension(plugin, CLAP_EXT_STATE));
    }

    ~Instrument() {
        stop();
        plugin->destroy(plugin);
    }

    bool start() {
        if (!plugin->activate(plugin, rate, 1, maxFrames)) return false;
        active = plugin->start_processing(plugin);
        if (!active) plugin->deactivate(plugin);
        return active;
    }

    void stop() {
        if (!active) return;
        plugin->stop_processing(plugin);
        plugin->deactivate(plugin);
        active = false;
    }

    NSData *save() const {
        NSMutableData *bytes = [NSMutableData data];
        clap_ostream_t stream{(__bridge void *)bytes,
            [](const clap_ostream_t *s, const void *src, uint64_t size) -> int64_t {
                [(__bridge NSMutableData *)s->ctx appendBytes:src length:size];
                return size;
            }};
        return state->save(plugin, &stream) ? bytes : nil;
    }

    bool load(NSData *bytes) {
        struct Reader { const uint8_t *next; size_t left; };
        Reader reader{static_cast<const uint8_t *>(bytes.bytes), bytes.length};
        clap_istream_t stream{&reader,
            [](const clap_istream_t *s, void *dst, uint64_t size) -> int64_t {
                auto &r = *static_cast<Reader *>(s->ctx);
                size = std::min<uint64_t>(size, r.left);
                if (!size) return 0;
                std::memcpy(dst, r.next, size);
                r.next += size;
                r.left -= size;
                return size;
            }};
        return state->load(plugin, &stream);
    }
};

// AU events are relative to the upcoming render slice. Keep equal-time
// messages in arrival order (e.g. program change before note-on).
struct MidiBlock {
    std::array<clap_event_midi_t, 2048> messages;
    uint32_t count = 0;
    clap_input_events_t input{
        this,
        [](const clap_input_events_t *list) { return static_cast<MidiBlock *>(list->ctx)->count; },
        [](const clap_input_events_t *list, uint32_t i) -> const clap_event_header_t * {
            return &static_cast<MidiBlock *>(list->ctx)->messages[i].header;
        }};

    OSStatus add(UInt32 status, UInt32 a, UInt32 b, UInt32 offset) {
        if (count == messages.size()) return kAudioUnitErr_CannotDoInCurrentContext;
        const UInt32 frame = offset & kMusicDeviceSampleFrameMask_SampleOffset;
        auto i = count++;
        while (i && messages[i - 1].header.time > frame) {
            messages[i] = messages[i - 1];
            --i;
        }
        messages[i] = {{sizeof(clap_event_midi_t), frame, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_MIDI, 0},
                       0, {uint8_t(status), uint8_t(a & 127), uint8_t(b & 127)}};
        return noErr;
    }
};

} // namespace

ausdk::AUMutex &auEditorMutex(const clap_host_t *host) {
    return Instrument::fromHost(host).editorMutex;
}

void au_begin_engine_edit(const clap_host_t *host) {
    Instrument::fromHost(host).gate.lock();
}

void au_end_engine_edit(const clap_host_t *host) {
    Instrument::fromHost(host).gate.unlock();
}

@interface PoryaaaaAUView : NSView
- (instancetype)initWithInstrument:(const std::shared_ptr<Instrument> &)instrument;
@end

@implementation PoryaaaaAUView {
    std::shared_ptr<Instrument> _instrument;
}

- (instancetype)initWithInstrument:(const std::shared_ptr<Instrument> &)instrument {
    self = [super initWithFrame:NSZeroRect];
    if (!self || instrument->editorOpen) return nil;
    const auto *gui = instrument->gui;
    const auto *plugin = instrument->plugin;
    if (!gui->create(plugin, CLAP_WINDOW_API_COCOA, false)) return nil;
    _instrument = instrument;
    instrument->editorOpen = true;
    uint32_t width, height;
    gui->get_size(plugin, &width, &height);
    [super setFrameSize:NSMakeSize(width, height)];
    clap_window_t parent{};
    parent.api = CLAP_WINDOW_API_COCOA;
    parent.cocoa = (__bridge void *)self;
    if (!gui->set_parent(plugin, &parent) || !gui->show(plugin)) return nil;
    return self;
}

- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    if (_instrument && size.width > 0 && size.height > 0)
        _instrument->gui->set_size(_instrument->plugin, size.width, size.height);
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    NSSize size = self.bounds.size;
    if (_instrument && self.window && size.width > 0 && size.height > 0)
        _instrument->gui->set_size(_instrument->plugin, size.width, size.height);
}

- (void)dealloc {
    if (_instrument) {
        std::lock_guard guard(_instrument->editorMutex);
        _instrument->gui->hide(_instrument->plugin);
        _instrument->gui->destroy(_instrument->plugin);
        _instrument->editorOpen = false;
    }
}
@end

@implementation PoryaaaaAUViewFactory
- (unsigned)interfaceVersion { return 0; }
- (NSString *)description { return @"Poryaaaa"; }
- (NSView *)uiViewForAudioUnit:(AudioUnit)unit withSize:(NSSize)size {
    CFTypeRef view = nullptr;
    UInt32 length = sizeof(view);
    if (AudioUnitGetProperty(unit, kCreateEditor, globalScope, 0, &view, &length) != noErr)
        return nil;
    return CFBridgingRelease(view);
}
@end

class PoryaaaaAU final : public ausdk::MusicDeviceBase {
    using Base = ausdk::MusicDeviceBase;
    std::shared_ptr<Instrument> instrument = std::make_shared<Instrument>(this);
    MidiBlock midi[2];
    MidiBlock *pending = &midi[0];
    MidiBlock *events = &midi[1];
    RenderGate midiGate;

public:
    explicit PoryaaaaAU(AudioComponentInstance ci) : Base(ci, 0, 1) {
        // The SDK takes this lock for non-realtime entry points only.
        SetMutex(&instrument->editorMutex);
    }
    ~PoryaaaaAU() override {
        std::lock_guard guard(instrument->editorMutex);
        SetMutex(nullptr);
        instrument->owner = nullptr;
    }

    bool CanScheduleParameters() const override { return false; }
    bool StreamFormatWritable(AudioUnitScope scope, AudioUnitElement element) override {
        return scope == kAudioUnitScope_Output && element == 0 && !IsInitialized();
    }
    bool ValidFormat(AudioUnitScope scope, AudioUnitElement element,
                     const AudioStreamBasicDescription &format) override {
        return scope == kAudioUnitScope_Output && element == 0 &&
               format.mChannelsPerFrame == 2 && format.mSampleRate >= 8000 &&
               format.mSampleRate <= 384000 && Base::ValidFormat(scope, element, format);
    }
    UInt32 SupportedNumChannels(const AUChannelInfo **info) override {
        static const AUChannelInfo stereo{0, 2};
        if (info) *info = &stereo;
        return 1;
    }

    OSStatus Initialize() override {
        std::lock_guard lock(instrument->gate);
        instrument->rate = Output(0).GetStreamFormat().mSampleRate;
        instrument->maxFrames = GetMaxFramesPerSlice();
        return instrument->start() ? noErr : kAudioUnitErr_FailedInitialization;
    }
    void Cleanup() override {
        std::lock_guard lock(instrument->gate);
        instrument->stop();
        std::lock_guard queue(midiGate);
        pending->count = 0;
        Base::Cleanup();
    }
    OSStatus Reset(AudioUnitScope scope, AudioUnitElement element) override {
        std::unique_lock lock(instrument->gate, std::try_to_lock);
        std::unique_lock queue(midiGate, std::try_to_lock);
        if (!lock || !queue) return kAudioUnitErr_CannotDoInCurrentContext;
        pending->count = 0;
        if (instrument->active) instrument->plugin->reset(instrument->plugin);
        return Base::Reset(scope, element);
    }

    OSStatus MIDIEvent(UInt32 status, UInt32 a, UInt32 b, UInt32 offset) override {
        if (!IsInitialized()) return kAudioUnitErr_Uninitialized;
        std::unique_lock lock(midiGate, std::try_to_lock);
        if (!lock) return kAudioUnitErr_CannotDoInCurrentContext;
        return pending->add(status, a, b, offset);
    }

    OSStatus StartNote(MusicDeviceInstrumentID, MusicDeviceGroupID group, NoteInstanceID *note,
                       UInt32 offset, const MusicDeviceNoteParams &params) override {
        if (params.argCount < 2 || !(params.mPitch >= 0 && params.mPitch < 128 &&
                                     params.mVelocity >= 0 && params.mVelocity < 128)) return kAudio_ParamError;
        const auto key = std::min(127u, UInt32(std::lround(params.mPitch)));
        if (note) *note = key;
        return MIDIEvent(0x90 | (group & 15), key, std::min(127u, UInt32(std::lround(params.mVelocity))), offset);
    }

    OSStatus StopNote(MusicDeviceGroupID group, NoteInstanceID note, UInt32 offset) override {
        return MIDIEvent(0x80 | (group & 15), note, 0, offset);
    }

    OSStatus Render(AudioUnitRenderActionFlags &flags, const AudioTimeStamp &, UInt32 frames) override {
        if (frames == 0) return noErr;
        float *channels[] = {Output(0).GetFloat32ChannelData(0), Output(0).GetFloat32ChannelData(1)};
        std::unique_lock lock(instrument->gate, std::try_to_lock);
        if (!lock || !instrument->active) {
            for (auto *ch : channels) std::fill_n(ch, frames, 0.f);
            flags |= kAudioUnitRenderAction_OutputIsSilence;
            return noErr;
        }
        flags &= ~kAudioUnitRenderAction_OutputIsSilence;

        // Swap the inbox in constant time. New MIDI can arrive while the
        // engine renders. If the producer is busy, consume it next block.
        {
            std::unique_lock queue(midiGate, std::try_to_lock);
            if (queue) std::swap(pending, events);
        }
        for (auto i = events->count; i && events->messages[i - 1].header.time >= frames; --i)
            events->messages[i - 1].header.time = frames - 1;

        clap_event_transport_t transport{};
        transport.header = {sizeof(transport), 0, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_TRANSPORT, 0};
        auto &host = GetHostCallbackInfo();
        Boolean playing = false;
        OSStatus status = host.transportStateProc2
            ? host.transportStateProc2(host.hostUserData, &playing, nullptr, nullptr, nullptr,
                                       nullptr, nullptr, nullptr)
            : CallHostTransportState(&playing, nullptr, nullptr, nullptr, nullptr, nullptr);
        if (status == noErr && playing) transport.flags |= CLAP_TRANSPORT_IS_PLAYING;
        if (CallHostBeatAndTempo(nullptr, &transport.tempo) == noErr &&
            transport.tempo > 0 && transport.tempo <= 65535)
            transport.flags |= CLAP_TRANSPORT_HAS_TEMPO;

        clap_audio_buffer_t output{};
        output.data32 = channels;
        output.channel_count = 2;
        clap_process_t process{};
        process.steady_time = -1;
        process.frames_count = frames;
        process.transport = &transport;
        process.audio_outputs = &output;
        process.audio_outputs_count = 1;
        process.in_events = &events->input;
        const auto result = instrument->plugin->process(instrument->plugin, &process);
        events->count = 0;
        return result == CLAP_PROCESS_ERROR ? kAudioUnitErr_FailedInitialization : noErr;
    }

    OSStatus SaveState(CFPropertyListRef *out) override {
        OSStatus status = Base::SaveState(out);
        if (status != noErr) return status;
        NSData *state = instrument->save();
        if (!state) {
            CFRelease(*out);
            *out = nullptr;
            return kAudioUnitErr_InvalidPropertyValue;
        }
        NSMutableDictionary *preset = (__bridge NSMutableDictionary *)*out;
        preset[@"PoryaaaaState"] = state;
        return noErr;
    }

    OSStatus RestoreState(CFPropertyListRef value) override {
        if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID())
            return kAudioUnitErr_InvalidPropertyValue;
        NSDictionary *preset = (__bridge NSDictionary *)value;
        NSData *state = preset[@"PoryaaaaState"];
        if (![state isKindOfClass:NSData.class]) return kAudioUnitErr_InvalidPropertyValue;
        // This instrument has no native AU parameter records. All settings
        // live in PoryaaaaState, so reject unexpected SDK parameter data.
        NSData *parameters = preset[@kAUPresetDataKey];
        if (parameters && (![parameters isKindOfClass:NSData.class] || parameters.length))
            return kAudioUnitErr_InvalidPropertyValue;
        OSStatus status = Base::RestoreState(value);
        if (status != noErr) return status;

        // A project may be restored either before or after initialization.
        // Never replace a bank while a sounding note still references it.
        std::lock_guard lock(instrument->gate);
        NSData *previous = instrument->save();
        const bool active = instrument->active;
        instrument->stop();
        const bool loaded = instrument->load(state);
        if (!loaded) instrument->load(previous);
        if (active && !instrument->start()) return kAudioUnitErr_FailedInitialization;
        return loaded ? noErr : kAudioUnitErr_InvalidPropertyValue;
    }

    OSStatus GetPropertyInfo(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element,
                             UInt32 &size, bool &writable) override {
        if (id == kAudioUnitProperty_CocoaUI || id == kCreateEditor) {
            if (scope != globalScope) return kAudioUnitErr_InvalidScope;
            if (element != 0) return kAudioUnitErr_InvalidElement;
            size = id == kCreateEditor ? sizeof(CFTypeRef) : sizeof(AudioUnitCocoaViewInfo);
            writable = false;
            return noErr;
        }
        return Base::GetPropertyInfo(id, scope, element, size, writable);
    }

    OSStatus GetProperty(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element,
                         void *out) override {
        if (id == kAudioUnitProperty_CocoaUI) {
            auto *info = static_cast<AudioUnitCocoaViewInfo *>(out);
            Class factory = PoryaaaaAUViewFactory.class;
            info->mCocoaAUViewBundleLocation = (__bridge_retained CFURLRef)[NSBundle bundleForClass:factory].bundleURL;
            info->mCocoaAUViewClass[0] = (__bridge_retained CFStringRef)NSStringFromClass(factory);
            return noErr;
        }
        if (id == kCreateEditor) {
            if (![NSThread isMainThread]) return kAudioUnitErr_CannotDoInCurrentContext;
            NSView *view = [[PoryaaaaAUView alloc] initWithInstrument:instrument];
            if (!view) return kAudioUnitErr_FailedInitialization;
            *static_cast<CFTypeRef *>(out) = CFBridgingRetain(view);
            return noErr;
        }
        return Base::GetProperty(id, scope, element, out);
    }
};

AUSDK_COMPONENT_ENTRY(ausdk::AUMusicDeviceFactory, PoryaaaaAU)
