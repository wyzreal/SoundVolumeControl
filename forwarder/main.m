#import <CoreAudio/AudioHardware.h>
#import <Foundation/Foundation.h>

#include "AudioProcessor.h"
#include "PhysicalOutput.h"
#include "OutputActivity.h"
#include "ForwarderStatus.h"
#include "SharedAudio.h"
#include "SecureAudio.h"
#include "StartupTiming.h"
#include "SharedAudioReader.h"
#include "SoundVolumeControlIDs.h"
#include "VolumeCurve.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sysexits.h>
#include <time.h>
#include <unistd.h>
#include <dispatch/dispatch.h>
#include <os/log.h>

#define SVC_FORWARDER_BUNDLE_ID "org.soundvolumecontrol.forwarder"

typedef struct {
    AudioDeviceID virtualDevice;
    AudioDeviceID physicalDevice;
    AudioDeviceIOProcID physicalIOProcID;
    AudioDeviceIOProcID virtualIOProcID;
    const SVCSharedAudio *sharedAudio;
    SVCReaderConnection *secureReader;
    SVCSharedAudioReader sharedAudioReader;
    Float32 *stereoScratch;
    UInt32 scratchCapacityFrames;
    bool volumeListenerInstalled;
    bool muteListenerInstalled;
    bool defaultListenerInstalled;
    bool activityListenerInstalled;
    bool physicalIORunning;
    uint64_t idleSince;
    SVCGainProcessor gainProcessor;
    SVCPhysicalOutput physicalOutput;
    _Atomic(UInt32) validatedGeneration;
    bool diagnostics;
    _Atomic(UInt64) callbackCount;
    _Atomic(UInt64) forwardedFrameCount;
    _Atomic(UInt64) nonSilentCallbackCount;
} SVCForwarderContext;

typedef struct {
    _Atomic(bool) toneEnabled;
    Float64 phase;
    Float64 phaseIncrement;
} SVCWakeContext;

static volatile sig_atomic_t gShouldStop = 0;
static dispatch_semaphore_t gStateSemaphore;
static _Atomic(UInt32) gPhysicalGeneration = 1;
static bool gStatusJSON;

static void EmitStatus(NSString *event, NSString *detail) {
    if (!gStatusJSON) return;
    NSDictionary *record = detail == nil ? @{@"event": event}
                                         : @{@"event": event, @"detail": detail};
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:0 error:NULL];
    if (json != nil) {
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
        fflush(stdout);
    }
}

static void ReportHelperError(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void ReportHelperError(const char *format, ...) {
    char *message = NULL;
    va_list args;
    va_start(args, format);
    int length = vasprintf(&message, format, args);
    va_end(args);
    const char *text = length >= 0 ? message : "Audio helper failed.";
    fprintf(stderr, "%s\n", text);
    NSString *detail = [NSString stringWithUTF8String:text];
    EmitStatus(SVC_STATUS_ERROR, detail != nil ? detail : @"Audio helper failed.");
    if (length >= 0) free(message);
}

static void HandleSignal(int signalNumber) {
    (void)signalNumber;
    gShouldStop = 1;
}

static OSStatus PhysicalConfigurationChanged(AudioObjectID object, UInt32 count,
                                             const AudioObjectPropertyAddress addresses[],
                                             void *clientData) {
    (void)object;
    (void)count;
    (void)addresses;
    (void)clientData;
    atomic_fetch_add_explicit(&gPhysicalGeneration, 1, memory_order_release);
    dispatch_semaphore_signal(gStateSemaphore);
    return noErr;
}

static bool PhysicalOutputIsCurrent(SVCForwarderContext *context) {
    return atomic_load_explicit(&context->validatedGeneration, memory_order_acquire)
        == atomic_load_explicit(&gPhysicalGeneration, memory_order_acquire);
}

static bool ValidatePhysicalOutput(SVCForwarderContext *context) {
    UInt32 generation = atomic_load_explicit(&gPhysicalGeneration, memory_order_acquire);
    if (generation == atomic_load_explicit(&context->validatedGeneration, memory_order_relaxed)) {
        return true;
    }
    UInt32 stereo[2];
    const char *error = SVCPhysicalOutputRead(&context->physicalOutput, stereo);
    if (error != NULL) {
        ReportHelperError("%s", error);
        return false;
    }
    SVCGainProcessorSetStereoChannels(&context->gainProcessor, stereo[0], stereo[1]);
    atomic_store_explicit(&context->validatedGeneration, generation, memory_order_release);
    return true;
}

static OSStatus DefaultOutputChanged(AudioObjectID objectID,
                                     UInt32 numberAddresses,
                                     const AudioObjectPropertyAddress addresses[],
                                     void *clientData) {
    (void)objectID;
    (void)numberAddresses;
    (void)addresses;
    (void)clientData;
    if (gStateSemaphore != nil) {
        dispatch_semaphore_signal(gStateSemaphore);
    }
    return noErr;
}

static AudioObjectPropertyAddress Address(AudioObjectPropertySelector selector,
                                          AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress) {
        .mSelector = selector,
        .mScope = scope,
        .mElement = kAudioObjectPropertyElementMain,
    };
}

static void FourCC(OSStatus status, char result[5]) {
    UInt32 raw = (UInt32)status;
    result[0] = (char)((raw >> 24) & 0xff);
    result[1] = (char)((raw >> 16) & 0xff);
    result[2] = (char)((raw >> 8) & 0xff);
    result[3] = (char)(raw & 0xff);
    result[4] = '\0';
    for (size_t index = 0; index < 4; ++index) {
        if (result[index] < 32 || result[index] > 126) {
            result[index] = '?';
        }
    }
}

static void ReportStatus(const char *operation, OSStatus status) {
    char code[5];
    FourCC(status, code);
    ReportHelperError("%s failed: %d ('%s')", operation, status, code);
}

// A full-duplex device must not start its input streams for this output-only app.
static OSStatus DisableInputStreams(AudioDeviceID device,
                                    AudioDeviceIOProcID ioProc) {
    AudioObjectPropertyAddress streams = Address(
        kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput
    );
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(device, &streams,
                                                    0, NULL, &size);
    if (status != noErr || size == 0) {
        return status;
    }
    UInt32 count = size / sizeof(AudioStreamID);
    size_t usageSize = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn)
        + count * sizeof(UInt32);
    AudioHardwareIOProcStreamUsage *usage = calloc(1, usageSize);
    if (usage == NULL) {
        return kAudioHardwareUnspecifiedError;
    }
    _Static_assert(sizeof(usage->mIOProc) == sizeof(ioProc), "IOProc pointer size");
    memcpy(&usage->mIOProc, &ioProc, sizeof(ioProc));
    usage->mNumberStreams = count;
    AudioObjectPropertyAddress address = Address(
        kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput
    );
    status = AudioObjectSetPropertyData(device, &address, 0, NULL,
                                        (UInt32)usageSize, usage);
    free(usage);
    return status;
}

static bool ReadUInt32(AudioObjectID objectID,
                       AudioObjectPropertyAddress address,
                       UInt32 *value) {
    UInt32 size = sizeof(*value);
    return AudioObjectGetPropertyData(objectID, &address,
                                      0, NULL, &size, value) == noErr;
}

static bool ReadFloat32(AudioObjectID objectID,
                        AudioObjectPropertyAddress address,
                        Float32 *value) {
    UInt32 size = sizeof(*value);
    return AudioObjectGetPropertyData(objectID, &address,
                                      0, NULL, &size, value) == noErr;
}

static bool ReadFloat64(AudioObjectID objectID,
                        AudioObjectPropertyAddress address,
                        Float64 *value) {
    UInt32 size = sizeof(*value);
    return AudioObjectGetPropertyData(objectID, &address,
                                      0, NULL, &size, value) == noErr;
}

static CFStringRef CopyStringProperty(AudioObjectID objectID,
                                      AudioObjectPropertyAddress address) {
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(objectID, &address, 0, NULL,
                                   &size, &value) != noErr) {
        return NULL;
    }
    return value;
}

static AudioDeviceID FindDeviceByUID(CFStringRef uid) {
    if (uid == NULL) {
        return kAudioObjectUnknown;
    }
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = Address(
        kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal
    );
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address,
                                   sizeof(uid), &uid,
                                   &size, &device) != noErr) {
        return kAudioObjectUnknown;
    }
    return device;
}

static int ChannelCount(AudioDeviceID device,
                        AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = Address(
        kAudioDevicePropertyStreamConfiguration, scope
    );
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) != noErr
        || size < sizeof(UInt32)) {
        return 0;
    }
    AudioBufferList *list = malloc(size);
    if (list == NULL) {
        return 0;
    }
    if (AudioObjectGetPropertyData(device, &address, 0, NULL,
                                   &size, list) != noErr) {
        free(list);
        return 0;
    }
    int count = 0;
    for (UInt32 index = 0; index < list->mNumberBuffers; ++index) {
        count += (int)list->mBuffers[index].mNumberChannels;
    }
    free(list);
    return count;
}

static bool IsPhysicalOutput(AudioDeviceID device,
                             AudioDeviceID virtualDevice) {
    if (device == kAudioObjectUnknown || device == virtualDevice
        || ChannelCount(device, kAudioObjectPropertyScopeOutput) <= 0) {
        return false;
    }
    UInt32 transport = kAudioDeviceTransportTypeUnknown;
    if (!ReadUInt32(device,
                    Address(kAudioDevicePropertyTransportType,
                            kAudioObjectPropertyScopeGlobal),
                    &transport)) {
        return false;
    }
    return transport != kAudioDeviceTransportTypeVirtual
        && transport != kAudioDeviceTransportTypeAggregate;
}

static int TransportPriority(UInt32 transport) {
    switch (transport) {
        case kAudioDeviceTransportTypeHDMI:
        case kAudioDeviceTransportTypeDisplayPort:
            return 100;
        case kAudioDeviceTransportTypeUSB:
        case kAudioDeviceTransportTypeThunderbolt:
            return 90;
        case kAudioDeviceTransportTypeBuiltIn:
            return 60;
        case kAudioDeviceTransportTypeBluetooth:
        case kAudioDeviceTransportTypeBluetoothLE:
            return 40;
        case kAudioDeviceTransportTypeAirPlay:
            return 30;
        default:
            return 10;
    }
}

static AudioDeviceID BestAvailablePhysicalOutput(AudioDeviceID virtualDevice) {
    AudioObjectPropertyAddress address = Address(
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal
    );
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address,
                                       0, NULL, &size) != noErr
        || size == 0) {
        return kAudioObjectUnknown;
    }
    AudioDeviceID *devices = malloc(size);
    if (devices == NULL) {
        return kAudioObjectUnknown;
    }
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address,
                                   0, NULL, &size, devices) != noErr) {
        free(devices);
        return kAudioObjectUnknown;
    }

    AudioDeviceID best = kAudioObjectUnknown;
    int bestPriority = -1;
    size_t count = size / sizeof(AudioDeviceID);
    for (size_t index = 0; index < count; ++index) {
        AudioDeviceID candidate = devices[index];
        if (!IsPhysicalOutput(candidate, virtualDevice)) {
            continue;
        }
        UInt32 transport = 0;
        (void)ReadUInt32(candidate,
                         Address(kAudioDevicePropertyTransportType,
                                 kAudioObjectPropertyScopeGlobal),
                         &transport);
        int priority = TransportPriority(transport);
        if (priority > bestPriority) {
            best = candidate;
            bestPriority = priority;
        }
    }
    free(devices);
    return best;
}

static void PersistPhysicalUID(CFStringRef uid) {
    if (uid == NULL) {
        return;
    }
    CFPreferencesSetAppValue(CFSTR("physicalDeviceUID"), uid,
                             CFSTR(SVC_FORWARDER_BUNDLE_ID));
    (void)CFPreferencesAppSynchronize(CFSTR(SVC_FORWARDER_BUNDLE_ID));
}

static AudioDeviceID SelectPhysicalOutput(AudioDeviceID virtualDevice,
                                          NSString *explicitUID) {
    if (explicitUID != nil) {
        AudioDeviceID device = FindDeviceByUID((__bridge CFStringRef)explicitUID);
        return IsPhysicalOutput(device, virtualDevice)
            ? device : kAudioObjectUnknown;
    }

    AudioDeviceID currentDefault = kAudioObjectUnknown;
    (void)ReadUInt32(kAudioObjectSystemObject,
                     Address(kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioObjectPropertyScopeGlobal),
                     &currentDefault);
    if (IsPhysicalOutput(currentDefault, virtualDevice)) {
        return currentDefault;
    }

    CFPropertyListRef saved = CFPreferencesCopyAppValue(
        CFSTR("physicalDeviceUID"), CFSTR(SVC_FORWARDER_BUNDLE_ID)
    );
    AudioDeviceID savedDevice = kAudioObjectUnknown;
    if (saved != NULL && CFGetTypeID(saved) == CFStringGetTypeID()) {
        savedDevice = FindDeviceByUID((CFStringRef)saved);
    }
    if (saved != NULL) {
        CFRelease(saved);
    }
    if (IsPhysicalOutput(savedDevice, virtualDevice)) {
        return savedDevice;
    }
    return BestAvailablePhysicalOutput(virtualDevice);
}

static AudioDeviceID DefaultOutput(void) {
    AudioDeviceID device = kAudioObjectUnknown;
    (void)ReadUInt32(kAudioObjectSystemObject,
                     Address(kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioObjectPropertyScopeGlobal),
                     &device);
    return device;
}

static Float32 SoftwareGain(AudioDeviceID virtualDevice) {
    Float32 scalar = 1.0f;
    UInt32 mute = 0;
    (void)ReadFloat32(virtualDevice,
                      Address(kAudioDevicePropertyVolumeScalar,
                              kAudioObjectPropertyScopeOutput),
                      &scalar);
    (void)ReadUInt32(virtualDevice,
                     Address(kAudioDevicePropertyMute,
                             kAudioObjectPropertyScopeOutput),
                     &mute);
    if (mute != 0) {
        return 0.0f;
    }
    return SVCVolumeScalarToGain(scalar);
}

static OSStatus ControlChanged(AudioObjectID objectID,
                               UInt32 numberAddresses,
                               const AudioObjectPropertyAddress addresses[],
                               void *clientData) {
    (void)objectID;
    (void)numberAddresses;
    (void)addresses;
    SVCForwarderContext *context = clientData;
    SVCGainProcessorSetTarget(&context->gainProcessor,
                              SoftwareGain(context->virtualDevice));
    return noErr;
}

static UInt32 MaximumFrames(const AudioBufferList *list) {
    UInt32 maximum = 0;
    if (list == NULL) {
        return maximum;
    }
    for (UInt32 index = 0; index < list->mNumberBuffers; ++index) {
        const AudioBuffer *buffer = &list->mBuffers[index];
        if (buffer->mData == NULL || buffer->mNumberChannels == 0) {
            continue;
        }
        UInt32 frames = buffer->mDataByteSize
            / (sizeof(Float32) * buffer->mNumberChannels);
        if (frames > maximum) {
            maximum = frames;
        }
    }
    return maximum;
}

static SVCReaderConnection *MapDriverAudio(void) {
    char *requirement = SVCCopyBrokerRequirement(CFSTR(SVC_FORWARDER_BUNDLE_ID));
    if (requirement == NULL) { errno = EACCES; return NULL; }
    SVCReaderConnection *reader = SVCReaderOpenCancellable(
        SVC_BROKER_READER, requirement, true, SVC_BUFFER_STARTUP_SECONDS, &gShouldStop);
    free(requirement);
    return reader;
}

static bool ContainsNonSilentFloat(const AudioBufferList *list) {
    if (list == NULL) {
        return false;
    }
    for (UInt32 bufferIndex = 0;
         bufferIndex < list->mNumberBuffers;
         ++bufferIndex) {
        const AudioBuffer *buffer = &list->mBuffers[bufferIndex];
        if (buffer->mData == NULL) {
            continue;
        }
        const Float32 *samples = buffer->mData;
        UInt32 count = buffer->mDataByteSize / sizeof(Float32);
        for (UInt32 index = 0; index < count; ++index) {
            if (fabsf(samples[index]) > 0.000001f) {
                return true;
            }
        }
    }
    return false;
}

static OSStatus ForwardIO(AudioDeviceID inDevice,
                          const AudioTimeStamp *inNow,
                          const AudioBufferList *inInputData,
                          const AudioTimeStamp *inInputTime,
                          AudioBufferList *outOutputData,
                          const AudioTimeStamp *inOutputTime,
                          void *inClientData) {
    (void)inDevice;
    (void)inNow;
    (void)inInputData;
    (void)inInputTime;
    (void)inOutputTime;
    SVCForwarderContext *context = inClientData;
    atomic_fetch_add_explicit(&context->callbackCount, 1, memory_order_relaxed);

    // HAL supplies cleared output buffers. Leave them untouched until the
    // control thread has validated the formats and published the channel map.
    if (!PhysicalOutputIsCurrent(context)) return noErr;
    UInt32 frames = MaximumFrames(outOutputData);
    if (frames > context->scratchCapacityFrames) {
        frames = context->scratchCapacityFrames;
    }
    UInt32 rendered = SVCSharedAudioReaderRead(
        &context->sharedAudioReader, context->stereoScratch, frames
    );
    AudioBufferList input = {
        .mNumberBuffers = 1,
        .mBuffers = {{
            .mNumberChannels = kSVCSharedAudioChannelCount,
            .mDataByteSize = frames * kSVCSharedAudioChannelCount
                * sizeof(Float32),
            .mData = context->stereoScratch,
        }},
    };
    atomic_fetch_add_explicit(&context->forwardedFrameCount,
                              rendered,
                              memory_order_relaxed);
    if (context->diagnostics && ContainsNonSilentFloat(&input)) {
        atomic_fetch_add_explicit(&context->nonSilentCallbackCount,
                                  1, memory_order_relaxed);
    }
    if (PhysicalOutputIsCurrent(context)) {
        SVCGainProcessorProcess(&context->gainProcessor, &input, outOutputData);
    }
    return noErr;
}

static OSStatus WakeVirtualIO(AudioDeviceID inDevice,
                              const AudioTimeStamp *inNow,
                              const AudioBufferList *inInputData,
                              const AudioTimeStamp *inInputTime,
                              AudioBufferList *outOutputData,
                              const AudioTimeStamp *inOutputTime,
                              void *inClientData) {
    (void)inDevice;
    (void)inNow;
    (void)inInputData;
    (void)inInputTime;
    (void)inOutputTime;
    SVCWakeContext *wake = inClientData;
    if (outOutputData == NULL) {
        return noErr;
    }
    for (UInt32 index = 0; index < outOutputData->mNumberBuffers; ++index) {
        AudioBuffer *buffer = &outOutputData->mBuffers[index];
        if (buffer->mData == NULL || buffer->mDataByteSize == 0) {
            continue;
        }
        if (wake == NULL
            || !atomic_load_explicit(&wake->toneEnabled,
                                     memory_order_relaxed)) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
            continue;
        }
        Float32 *samples = buffer->mData;
        UInt32 sampleCount = buffer->mDataByteSize / sizeof(Float32);
        UInt32 channels = buffer->mNumberChannels == 0
            ? 1 : buffer->mNumberChannels;
        for (UInt32 sampleIndex = 0;
             sampleIndex < sampleCount;
             sampleIndex += channels) {
            Float32 sample = 0.25f * (Float32)sin(wake->phase);
            wake->phase += wake->phaseIncrement;
            if (wake->phase >= 2.0 * M_PI) {
                wake->phase -= 2.0 * M_PI;
            }
            UInt32 frameEnd = sampleIndex + channels;
            if (frameEnd > sampleCount) {
                frameEnd = sampleCount;
            }
            for (UInt32 channelSample = sampleIndex;
                 channelSample < frameEnd;
                 ++channelSample) {
                samples[channelSample] = sample;
            }
        }
    }
    return noErr;
}

static const AudioObjectPropertyAddress virtualActivity = {
    kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain
};

// Only the control thread starts or stops the physical IOProc. If HAL cannot
// report activity reliably, keep I/O ready for the next client.
static bool UpdateOutputActivity(SVCForwarderContext *context) {
    if (!context->activityListenerInstalled) return true;
    UInt32 running = 0;
    bool known = ReadUInt32(context->virtualDevice, virtualActivity, &running);
    bool writerActive = atomic_load_explicit(&context->sharedAudio->writerActive, memory_order_acquire) != 0;
    bool desired = SVCPhysicalIOWanted(known, running != 0, writerActive,
                                       clock_gettime_nsec_np(CLOCK_MONOTONIC), &context->idleSince);
    if (desired == context->physicalIORunning) return true;
    OSStatus status = desired ? AudioDeviceStart(context->physicalDevice, context->physicalIOProcID)
                              : AudioDeviceStop(context->physicalDevice, context->physicalIOProcID);
    if (status != noErr) {
        ReportStatus(desired ? "resuming physical output" : "suspending physical output", status);
        return false;
    }
    os_log_info(OS_LOG_DEFAULT, "SoundVolumeControl physical I/O %{public}s",
                desired ? "resumed" : "suspended");
    context->physicalIORunning = desired;
    return true;
}

static void Cleanup(SVCForwarderContext *context) {
    AudioObjectPropertyAddress volume = Address(
        kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput
    );
    AudioObjectPropertyAddress mute = Address(
        kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput
    );
    if (context->activityListenerInstalled) {
        (void)AudioObjectRemovePropertyListener(context->virtualDevice, &virtualActivity,
                                                 DefaultOutputChanged, context);
    }
    if (context->physicalIOProcID != NULL) {
        if (context->physicalIORunning)
            (void)AudioDeviceStop(context->physicalDevice, context->physicalIOProcID);
        (void)AudioDeviceDestroyIOProcID(context->physicalDevice,
                                         context->physicalIOProcID);
        context->physicalIOProcID = NULL;
    }
    SVCPhysicalOutputClose(&context->physicalOutput);
    if (context->virtualIOProcID != NULL) {
        (void)AudioDeviceStop(context->virtualDevice,
                              context->virtualIOProcID);
        (void)AudioDeviceDestroyIOProcID(context->virtualDevice,
                                         context->virtualIOProcID);
        context->virtualIOProcID = NULL;
    }
    if (context->volumeListenerInstalled) {
        (void)AudioObjectRemovePropertyListener(context->virtualDevice,
                                                &volume,
                                                ControlChanged,
                                                context);
        context->volumeListenerInstalled = false;
    }
    if (context->muteListenerInstalled) {
        (void)AudioObjectRemovePropertyListener(context->virtualDevice,
                                                &mute,
                                                ControlChanged,
                                                context);
        context->muteListenerInstalled = false;
    }
    free(context->stereoScratch);
    context->stereoScratch = NULL;
    context->scratchCapacityFrames = 0;
    if (context->secureReader != NULL) {
        SVCReaderClose(context->secureReader);
        context->secureReader = NULL;
        context->sharedAudio = NULL;
    }
    if (context->defaultListenerInstalled) {
        AudioObjectPropertyAddress defaultOutput = Address(
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal
        );
        (void)AudioObjectRemovePropertyListener(kAudioObjectSystemObject,
                                                &defaultOutput,
                                                DefaultOutputChanged,
                                                context);
        context->defaultListenerInstalled = false;
    }
}

static void PrintUsage(const char *program) {
    fprintf(stderr,
            "usage: %s [--physical-uid UID] [--run-seconds N] "
            "[--diagnose] [--always-active] [--test-tone] "
            "[--remove-shared-audio] [" SVC_STATUS_OPTION "]\n",
            program);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *explicitPhysicalUID = nil;
        UInt32 runSeconds = 0;
        bool diagnostics = false;
        bool alwaysActive = false;
        bool testTone = false;
        bool removeSharedAudio = false;
        for (int index = 1; index < argc; ++index) {
            if (strcmp(argv[index], "--physical-uid") == 0
                && index + 1 < argc) {
                explicitPhysicalUID = [NSString stringWithUTF8String:argv[++index]];
            } else if (strcmp(argv[index], "--run-seconds") == 0
                       && index + 1 < argc) {
                char *end = NULL;
                unsigned long value = strtoul(argv[++index], &end, 10);
                if (end == NULL || *end != '\0' || value == 0 || value > 3600) {
                    PrintUsage(argv[0]);
                    return 64;
                }
                runSeconds = (UInt32)value;
            } else if (strcmp(argv[index], SVC_STATUS_OPTION) == 0) {
                gStatusJSON = true;
            } else if (strcmp(argv[index], "--diagnose") == 0) {
                diagnostics = true;
            } else if (strcmp(argv[index], "--always-active") == 0) {
                alwaysActive = true;
            } else if (strcmp(argv[index], "--test-tone") == 0) {
                testTone = true;
            } else if (strcmp(argv[index], "--remove-shared-audio") == 0) {
                removeSharedAudio = true;
            } else {
                PrintUsage(argv[0]);
                return 64;
            }
        }

        if (removeSharedAudio) {
            const char *names[] = {
                SVC_SHARED_AUDIO_NAME, SVC_LEGACY_SHARED_AUDIO_NAME,
            };
            for (size_t index = 0; index < sizeof(names) / sizeof(names[0]); ++index) {
                if (shm_unlink(names[index]) != 0 && errno != ENOENT) {
                    perror("shm_unlink");
                    return EXIT_FAILURE;
                }
            }
            return EXIT_SUCCESS;
        }

        FILE *progress = gStatusJSON ? stderr : stdout;
        SVCForwarderContext context = {
            .virtualDevice = kAudioObjectUnknown,
            .physicalDevice = kAudioObjectUnknown,
            .physicalIOProcID = NULL,
            .virtualIOProcID = NULL,
            .diagnostics = diagnostics,
        };
        atomic_init(&context.callbackCount, 0);
        atomic_init(&context.forwardedFrameCount, 0);
        atomic_init(&context.nonSilentCallbackCount, 0);
        atomic_init(&context.validatedGeneration, 0);
        gStateSemaphore = dispatch_semaphore_create(0);
        signal(SIGINT, HandleSignal);
        signal(SIGTERM, HandleSignal);

        context.virtualDevice = FindDeviceByUID(CFSTR(SVC_DEVICE_UID));
        if (context.virtualDevice == kAudioObjectUnknown) {
            ReportHelperError("Sound Volume is not installed or registered with CoreAudio.");
            return EXIT_FAILURE;
        }

        AudioObjectPropertyAddress defaultOutputAddress = Address(
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal
        );
        OSStatus status = AudioObjectAddPropertyListener(
            kAudioObjectSystemObject, &defaultOutputAddress,
            DefaultOutputChanged, &context
        );
        if (status != noErr) {
            ReportStatus("default-output listener", status);
            return EXIT_FAILURE;
        }
        context.defaultListenerInstalled = true;

        context.physicalDevice = SelectPhysicalOutput(context.virtualDevice,
                                                      explicitPhysicalUID);
        if (context.physicalDevice == kAudioObjectUnknown) {
            ReportHelperError("No eligible physical output is available.");
            Cleanup(&context);
            return EXIT_FAILURE;
        }

        CFStringRef physicalUIDRef = CopyStringProperty(
            context.physicalDevice,
            Address(kAudioDevicePropertyDeviceUID,
                    kAudioObjectPropertyScopeGlobal)
        );
        CFStringRef physicalNameRef = CopyStringProperty(
            context.physicalDevice,
            Address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal)
        );
        if (physicalUIDRef == NULL) {
            ReportHelperError("The selected physical output has no readable UID.");
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            return EXIT_FAILURE;
        }
        NSString *physicalUID = (__bridge NSString *)physicalUIDRef;
        NSString *physicalName = physicalNameRef == NULL
            ? @"Unnamed output" : (__bridge NSString *)physicalNameRef;
        PersistPhysicalUID(physicalUIDRef);
        fprintf(progress, "Physical output: %s (%s)\n",
               physicalName.UTF8String, physicalUID.UTF8String);

        Float64 virtualRate = 0;
        Float64 physicalRate = 0;
        (void)ReadFloat64(context.virtualDevice,
                          Address(kAudioDevicePropertyNominalSampleRate,
                                  kAudioObjectPropertyScopeGlobal),
                          &virtualRate);
        (void)ReadFloat64(context.physicalDevice,
                          Address(kAudioDevicePropertyNominalSampleRate,
                                  kAudioObjectPropertyScopeGlobal),
                          &physicalRate);
        if (virtualRate != physicalRate || virtualRate <= 0) {
            ReportHelperError("Sample-rate mismatch: Sound Volume %.0f Hz, physical %.0f Hz.",
                              virtualRate, physicalRate);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            return virtualRate == kSVCSampleRate ? EX_CONFIG : EXIT_FAILURE;
        }

        os_log_info(OS_LOG_DEFAULT, "SoundVolumeControl: waiting for authenticated driver buffer");
        context.secureReader = MapDriverAudio();
        if (gShouldStop) {
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) CFRelease(physicalNameRef);
            return EXIT_SUCCESS;
        }
        context.sharedAudio = context.secureReader == NULL ? NULL : SVCReaderAudio(context.secureReader);
        if (context.sharedAudio == NULL) {
            int error = errno;
            const char *detail = error == EACCES
                ? "Authentication rejected. Install the matching app, driver, and broker together."
                : error == EBUSY ? "Another audio helper is connected. Quit other copies of SoundVolumeControl."
                : error == ETIMEDOUT ? "The audio service is still starting. The menu app will retry automatically."
                : error == ECONNREFUSED ? "The audio service is unavailable. The menu app will retry automatically."
                : error == ECONNRESET ? "The audio service repeatedly disconnected during startup. Check the installed components."
                : "Invalid audio buffer response. Install the matching components together.";
            ReportHelperError("Driver buffer failed: %s (%d). %s", strerror(error), error, detail);
            os_log_error(OS_LOG_DEFAULT, "SoundVolumeControl: driver buffer startup failed with error %{public}d", error);
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            // A cold launch can exceed this attempt's deadline while macOS is
            // still starting/authenticating the broker. Let the menu app retry
            // with a fresh helper while keeping the physical output selected.
            // Exhausted resets can also mean remote signature rejection, so
            // keep them fatal after SVCReaderOpen's existing bounded retries.
            return error == ETIMEDOUT || error == ECONNREFUSED ? EX_TEMPFAIL : EXIT_FAILURE;
        }
        context.scratchCapacityFrames = kSVCSharedAudioCapacityFrames;
        context.stereoScratch = calloc(
            (size_t)context.scratchCapacityFrames,
            kSVCSharedAudioChannelCount * sizeof(Float32)
        );
        if (context.stereoScratch == NULL) {
            ReportHelperError("Unable to allocate the forwarding buffer.");
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            return EXIT_FAILURE;
        }
        UInt32 physicalBufferFrames = 512;
        (void)ReadUInt32(
            context.physicalDevice,
            Address(kAudioDevicePropertyBufferFrameSize,
                    kAudioObjectPropertyScopeGlobal),
            &physicalBufferFrames
        );
        UInt32 targetLatencyFrames = physicalBufferFrames * 4;
        if (targetLatencyFrames < 1024) {
            targetLatencyFrames = 1024;
        }
        SVCSharedAudioReaderInit(&context.sharedAudioReader,
                                 context.sharedAudio,
                                 targetLatencyFrames);
        fprintf(progress, "Driver buffer: output capture, %u-frame target latency\n",
               context.sharedAudioReader.targetLatencyFrames);

        Float32 initialGain = SoftwareGain(context.virtualDevice);
        SVCGainProcessorInit(&context.gainProcessor, initialGain,
                             virtualRate, 5.0);
        fprintf(progress, "Initial software gain: %.6f\n", initialGain);

        const char *configError = SVCPhysicalOutputObserve(&context.physicalOutput,
            context.physicalDevice, virtualRate, PhysicalConfigurationChanged, NULL);
        if (configError != NULL || !ValidatePhysicalOutput(&context)) {
            if (configError != NULL) ReportHelperError("%s", configError);
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) CFRelease(physicalNameRef);
            return configError == NULL ? EX_CONFIG : EXIT_FAILURE;
        }

        AudioObjectPropertyAddress volume = Address(
            kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput
        );
        AudioObjectPropertyAddress mute = Address(
            kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput
        );
        status = AudioObjectAddPropertyListener(
            context.virtualDevice, &volume, ControlChanged, &context
        );
        if (status == noErr) {
            context.volumeListenerInstalled = true;
            status = AudioObjectAddPropertyListener(
                context.virtualDevice, &mute, ControlChanged, &context
            );
            if (status == noErr) {
                context.muteListenerInstalled = true;
            }
        }
        if (status != noErr) {
            ReportStatus("AudioObjectAddPropertyListener", status);
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            return EXIT_FAILURE;
        }
        status = AudioDeviceCreateIOProcID(context.physicalDevice,
                                           ForwardIO, &context,
                                           &context.physicalIOProcID);
        if (status == noErr) {
            status = DisableInputStreams(context.physicalDevice,
                                          context.physicalIOProcID);
        }
        SVCWakeContext wakeContext = {
            .phase = 0.0,
            .phaseIncrement = 2.0 * M_PI * 440.0 / virtualRate,
        };
        atomic_init(&wakeContext.toneEnabled, false);
        if (status == noErr && testTone) {
            status = AudioDeviceCreateIOProcID(context.virtualDevice,
                                               WakeVirtualIO, &wakeContext,
                                               &context.virtualIOProcID);
        }
        if (status == noErr) {
            if (!alwaysActive) {
                context.activityListenerInstalled = AudioObjectAddPropertyListener(context.virtualDevice,
                    &virtualActivity, DefaultOutputChanged, &context) == noErr;
            }
            status = AudioDeviceStart(context.physicalDevice, context.physicalIOProcID);
            context.physicalIORunning = status == noErr;
        }
        if (status == noErr && testTone) {
            atomic_store_explicit(&wakeContext.toneEnabled, true,
                                  memory_order_relaxed);
            status = AudioDeviceStart(context.virtualDevice,
                                      context.virtualIOProcID);
        }
        if (status == noErr && testTone) {
            const struct timespec toneDuration = {
                .tv_sec = 1,
                .tv_nsec = 0,
            };
            (void)nanosleep(&toneDuration, NULL);
            atomic_store_explicit(&wakeContext.toneEnabled, false,
                                  memory_order_relaxed);
        }
        if (status != noErr) {
            ReportStatus("starting output forwarding IO", status);
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) {
                CFRelease(physicalNameRef);
            }
            return EXIT_FAILURE;
        }

        if (!ValidatePhysicalOutput(&context)) {
            Cleanup(&context);
            CFRelease(physicalUIDRef);
            if (physicalNameRef != NULL) CFRelease(physicalNameRef);
            return EX_CONFIG;
        }
        int exitStatus = EXIT_SUCCESS;
        time_t endTime = runSeconds == 0 ? 0 : time(NULL) + (time_t)runSeconds;
        fputs("Forwarder ready.\n", progress);
        fflush(progress);
        EmitStatus(SVC_STATUS_READY, nil);
        if (!alwaysActive && DefaultOutput() != context.virtualDevice) {
            fputs("Waiting for Sound Volume to become the macOS output.\n", progress);
            fflush(progress);
            while (!gShouldStop && (endTime == 0 || time(NULL) < endTime)
                   && SVCReaderIsAlive(context.secureReader)
                   && DefaultOutput() != context.virtualDevice) {
                if (!ValidatePhysicalOutput(&context)) {
                    exitStatus = EX_CONFIG;
                    break;
                }
                (void)dispatch_semaphore_wait(
                    gStateSemaphore,
                    dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)
                );
            }
        }
        if (exitStatus == EXIT_SUCCESS && !gShouldStop && (endTime == 0 || time(NULL) < endTime)
            && SVCReaderIsAlive(context.secureReader)) {
            fputs("Forwarding is active.\n", progress);
            EmitStatus(SVC_STATUS_ACTIVE, nil);
        }
        fflush(progress);
        while (exitStatus == EXIT_SUCCESS && !gShouldStop && (endTime == 0 || time(NULL) < endTime)) {
            if (!ValidatePhysicalOutput(&context)) {
                exitStatus = EX_CONFIG;
                break;
            }
            if (!SVCReaderIsAlive(context.secureReader)) {
                ReportHelperError("Audio broker failed: connection revoked or stopped.");
                exitStatus = EXIT_FAILURE;
                break;
            }
            if (!alwaysActive && DefaultOutput() != context.virtualDevice) {
                fputs("Sound Volume is no longer selected; stopping physical IO.\n", progress);
                EmitStatus(SVC_STATUS_DESELECTED, nil);
                break;
            }
            if (!UpdateOutputActivity(&context)) {
                exitStatus = EXIT_FAILURE;
                break;
            }
            (void)dispatch_semaphore_wait(
                gStateSemaphore,
                dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)
            );
        }

        if (diagnostics && context.sharedAudio != NULL) {
            fprintf(progress, "Driver callbacks: %u ProcessOutput, %u WriteMix; write frame %llu\n",
                   atomic_load(&context.sharedAudio->processOutputCount),
                   atomic_load(&context.sharedAudio->writeMixCount),
                   (unsigned long long)atomic_load(&context.sharedAudio->writeFrame));
        }
        Cleanup(&context);
        UInt64 callbacks = atomic_load_explicit(&context.callbackCount,
                                                memory_order_relaxed);
        UInt64 frames = atomic_load_explicit(&context.forwardedFrameCount,
                                             memory_order_relaxed);
        UInt64 nonSilent = atomic_load_explicit(&context.nonSilentCallbackCount,
                                                memory_order_relaxed);
        fprintf(progress, "Stopped: %llu callbacks, %llu forwarded frames",
               callbacks, frames);
        if (diagnostics) {
            fprintf(progress, ", %llu non-silent callbacks, %llu underruns, "
                   "%llu resynchronizations",
                   nonSilent,
                   context.sharedAudioReader.underrunCount,
                   context.sharedAudioReader.resyncCount);
        }
        fputc('\n', progress);

        CFRelease(physicalUIDRef);
        if (physicalNameRef != NULL) {
            CFRelease(physicalNameRef);
        }
        return exitStatus;
    }
}
