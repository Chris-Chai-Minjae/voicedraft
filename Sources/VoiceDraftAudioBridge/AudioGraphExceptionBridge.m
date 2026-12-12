// Portions adapted from Muesli-HQ/muesli (AudioGraphExceptionBridge.m @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
// Copyright (c) 2026 Pranav Hari
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: wraps AVAudioEngine operations and test exception injection in @try/@catch.

#import "AudioGraphExceptionBridge.h"
#import <AudioToolbox/AudioToolbox.h>

NSErrorDomain const VDAudioGraphExceptionErrorDomain = @"local.voicedraft.audio-graph-exception";

static NSError *VDErrorFromException(NSException *exception) {
    NSString *name = exception.name ?: @"NSException";
    NSString *reason = exception.reason ?: @"Audio graph operation threw an Objective-C exception";
    return [NSError errorWithDomain:VDAudioGraphExceptionErrorDomain
                               code:-1
                           userInfo:@{
        NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", name, reason],
        @"exceptionName": name
    }];
}

BOOL VDAudioGraphRunBlock(void (NS_NOESCAPE ^block)(void),
                          NSError * _Nullable * _Nullable error) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            *error = VDErrorFromException(exception);
        }
        return NO;
    }
}

BOOL VDAudioGraphReadInputFormat(AVAudioEngine *engine,
                                 AVAudioFormat * _Nullable * _Nonnull outFormat,
                                 NSError * _Nullable * _Nullable error) {
    return VDAudioGraphRunBlock(^{
        *outFormat = [engine.inputNode inputFormatForBus:0];
    }, error);
}

BOOL VDAudioGraphSetInputDevice(AVAudioEngine *engine,
                                AudioDeviceID deviceID,
                                NSError * _Nullable * _Nullable error) {
    __block OSStatus status = noErr;
    BOOL ok = VDAudioGraphRunBlock(^{
        AudioUnit audioUnit = engine.inputNode.audioUnit;
        if (audioUnit == NULL) {
            status = kAudioUnitErr_Uninitialized;
            return;
        }
        AudioDeviceID mutableID = deviceID;
        status = AudioUnitSetProperty(audioUnit,
                                      kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global,
                                      0,
                                      &mutableID,
                                      (UInt32)sizeof(AudioDeviceID));
    }, error);
    if (!ok) {
        return NO;
    }
    if (status != noErr) {
        if (error) {
            *error = [NSError errorWithDomain:NSOSStatusErrorDomain
                                       code:(NSInteger)status
                                   userInfo:@{NSLocalizedDescriptionKey: @"Failed to bind CoreAudio input device"}];
        }
        return NO;
    }
    return YES;
}

BOOL VDAudioGraphInstallInputTap(AVAudioEngine *engine,
                                 AVAudioFrameCount bufferSize,
                                 AVAudioFormat * _Nullable format,
                                 AVAudioNodeTapBlock block,
                                 NSError * _Nullable * _Nullable error) {
    return VDAudioGraphRunBlock(^{
        [engine.inputNode installTapOnBus:0 bufferSize:bufferSize format:format block:block];
    }, error);
}

BOOL VDAudioGraphRemoveInputTap(AVAudioEngine *engine,
                                NSError * _Nullable * _Nullable error) {
    return VDAudioGraphRunBlock(^{
        [engine.inputNode removeTapOnBus:0];
    }, error);
}

BOOL VDAudioGraphPrepareEngine(AVAudioEngine *engine,
                               NSError * _Nullable * _Nullable error) {
    return VDAudioGraphRunBlock(^{
        [engine prepare];
    }, error);
}

BOOL VDAudioGraphStartEngine(AVAudioEngine *engine,
                             NSError * _Nullable * _Nullable error) {
    @try {
        return [engine startAndReturnError:error];
    } @catch (NSException *exception) {
        if (error) {
            *error = VDErrorFromException(exception);
        }
        return NO;
    }
}

BOOL VDAudioGraphStopEngine(AVAudioEngine *engine,
                            NSError * _Nullable * _Nullable error) {
    return VDAudioGraphRunBlock(^{
        [engine stop];
    }, error);
}
