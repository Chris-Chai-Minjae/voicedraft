// Portions adapted from Muesli-HQ/muesli (AudioGraphExceptionBridge.h @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
// Copyright (c) 2026 Pranav Hari
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: scoped NSError exception bridge for AVAudioEngine & testable block runner.

#ifndef VD_AUDIO_GRAPH_EXCEPTION_BRIDGE_H
#define VD_AUDIO_GRAPH_EXCEPTION_BRIDGE_H

#import <AVFAudio/AVFAudio.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const VDAudioGraphExceptionErrorDomain;

BOOL VDAudioGraphReadInputFormat(AVAudioEngine *engine,
                                 AVAudioFormat * _Nullable * _Nonnull outFormat,
                                 NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphSetInputDevice(AVAudioEngine *engine,
                                AudioDeviceID deviceID,
                                NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphInstallInputTap(AVAudioEngine *engine,
                                 AVAudioFrameCount bufferSize,
                                 AVAudioFormat * _Nullable format,
                                 AVAudioNodeTapBlock block,
                                 NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphRemoveInputTap(AVAudioEngine *engine,
                                NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphPrepareEngine(AVAudioEngine *engine,
                               NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphStartEngine(AVAudioEngine *engine,
                             NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphStopEngine(AVAudioEngine *engine,
                            NSError * _Nullable * _Nullable error);

BOOL VDAudioGraphRunBlock(void (NS_NOESCAPE ^block)(void),
                          NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END

#endif /* VD_AUDIO_GRAPH_EXCEPTION_BRIDGE_H */
