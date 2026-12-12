# Third-Party Software Notices and Licenses

VoiceDraft for macOS incorporates or adapts code from the permissive open-source
projects listed below. All third-party components used by VoiceDraft are licensed
under **MIT**, **Apache-2.0** (including Swift runtime exceptions where applicable),
or **BSD-3-Clause**.

## Summary of Third-Party Components

| Component | Usage in VoiceDraft | License | Copyright Holder | Repository URL | Pinned Tag / Commit SHA |
|---|---|---|---|---|---|
| **Sauce** | Direct SwiftPM Dependency (`Package.swift`, `TextInsertion.swift`, `ShortcutRecorder.swift`) | `MIT` | `Copyright (c) 2015-2026 Clipy Project` | https://github.com/Clipy/Sauce | `v2.5.2` (`1fce89ccc9cbb091022c17ef8f9939901d4e951a`) |
| **Muesli** | Adapted Source Patterns (`ApplicationDelegate.swift`, `DictationSession.swift`, `SystemAudioController.swift` `AudioDuckingController`/`AudioRouteController`/`AudioRouteClassifier`, `TextInsertion.swift` `PasteKeyboardLayout`, `ShortcutRecorder.swift` `HotkeyShortcutCaptureState`, `build-app.sh` verification checks) | `MIT` | `Copyright (c) 2026 Pranav Hari` | https://github.com/Muesli-HQ/muesli | `main` (`51bf2884d7af522eb5e5906a6e92127153ea5c5c`) |
| **Parrot** | Adapted Source Patterns (`RecoveryAudioStore.swift` `WAVWriter`/RMS VAD, `DictationAudioEngine.swift` `InputDevice`/`DeviceWatcher`/`HostClock`/`Stats`, `PermissionsMonitor.swift`, `OnboardingView.swift` zero-polling reactivation, `ErrorSanitizer.swift` `LatencyLog`) | `MIT` | `Copyright (c) 2026 Humanitas Labs` | https://github.com/humanitas-labs/parrot | `v0.2.4` (`473bdee11c017cac084af24d63381207d7a3437b`) |
| **Hex** | Adapted Source Patterns (`HybridHotkeyEngine.swift` `HotKeyProcessor`/`doubleTapLock`/`DeviceModifierMask`/external HID/wake/#250) | `MIT` | `Copyright (c) 2025 Kit Langton` | https://github.com/kitlangton/Hex | `main` (`3e300721b8784ea19ede0359d8fbcca94cfb6a04`) |
| **BetterWispr** | Adapted Source Patterns (`DictationHUDPanel.swift`, `ResultPopupPanel.swift`, `WaveformView.swift`, `ContentView.swift` `InsightsView` `ViewThatFits`/`.numericText()`/`.monospacedDigit()` metric strip, `AppPickerPopover.swift` `AppRow` `NSWorkspace` lookup, `DictationAudioEngine.swift` `AudioInputs` `isPrivateAggregate` & observer) | `Apache-2.0` | `Copyright 2026 Kartik Labhshetwar` | https://github.com/opennookorg/betterwispr | `main` (`1fe15a50a296dee2cc6d35a8c1dc070680859723`) |
| **KeyboardShortcuts** | Adapted Micro-Patterns (`HotkeyController.swift` `CopySymbolicHotKeys`/`.maskSecondaryFn` normalization, `ShortcutRecorder.swift` resign-key/pause lifecycle) | `MIT` | `Copyright (c) Sindre Sorhus <sindresorhus@gmail.com> (https://sindresorhus.com)` | https://github.com/sindresorhus/KeyboardShortcuts | `3.1.0` (`772133d9dbe800fdac0473226822994c5c162c58`) |
| **OpenSuperWhisper** | Adapted Micro-Patterns (`AXWorker.swift` `FocusUtils` `AXUIElementSetMessagingTimeout` & `isValidCaretRect`, `DictationHUDPanel.swift`, `scripts/qa/manage_keyboard_layouts.sh`) | `MIT` | `Copyright (c) 2024 OpenSuperWhisper` | https://github.com/Starmel/OpenSuperWhisper | `develop` (`c8e6fe79d6851078940f459ab7dbc8ee39e2a97d`) |

### SwiftPM Dependencies (`Package.resolved` · FluidAudio and MLX Audio)

| Package | License | Pinned Version | Pinned Commit SHA | Repository URL |
|---|---|---|---|---|
| **FluidAudio** | `Apache-2.0` | `0.12.4` | `9830ce835881c0d0d40f90aabfaae3a6da5bebfb` | https://github.com/FluidInference/FluidAudio |
| **EventSource** | `MIT` | `1.5.1` | `86b5096ac59ab46e66bd1f6377c604bc1dab0bc2` | https://github.com/mattt/EventSource |
| **swift-asn1** | `Apache-2.0` | `1.7.3` | `3b6410f7dee09eb33cdd26260c5fd47fda19b0e2` | https://github.com/apple/swift-asn1 |
| **swift-collections** | `Apache-2.0 WITH Swift-exception` | `1.7.3` | `35a1edcb8ebd2bfe251d587f0b69e62af28f508c` | https://github.com/apple/swift-collections |
| **swift-crypto** | `Apache-2.0` | `4.5.2` | `da9d28d69ebe3894b18376c8f2395c2f37b8448f` | https://github.com/apple/swift-crypto |
| **swift-huggingface** | `Apache-2.0` | `1.0.2` | `4937896c2202083ddeb7af4396ab6be909c5b572` | https://github.com/huggingface/swift-huggingface |
| **swift-jinja** | `Apache-2.0` | `2.5.2` | `1e4d0dc69f7ec1277131fb3853808229c5991825` | https://github.com/huggingface/swift-jinja |
| **swift-transformers** | `Apache-2.0` | `1.4.0` | `402a8a1105f52038b0949d9596981fc9e32bed17` | https://github.com/huggingface/swift-transformers |
| **yyjson** | `MIT` | `0.13.0` | `6447536015f3d600f3d65323b10976103b337ca7` | https://github.com/ibireme/yyjson |
| **mlx-audio-swift** | `MIT` | `revision` | `ea001a1087a813abd1d73d7267fb9f807bddb319` | https://github.com/Neywa-Labs/mlx-audio-swift |
| **mlx-swift** | `MIT` | `0.33.1` | `4838dd67987ffb10bfa75005cdf5f8766171d3e8` | https://github.com/ml-explore/mlx-swift |
| **swift-numerics** | `Apache-2.0 with Swift Runtime Library Exception` | `1.1.1` | `0c0290ff6b24942dadb83a929ffaaa1481df04a2` | https://github.com/apple/swift-numerics |
| **zstd** | `BSD-3-Clause` | `1.6.0` | `916e8e70b33317d469a41ee837e47317807815c8` | https://github.com/facebook/zstd |

---

## 1. Clipy/Sauce (`MIT`)

Repository: https://github.com/Clipy/Sauce  
Pinned Release / Commit: `v2.5.2` (`1fce89ccc9cbb091022c17ef8f9939901d4e951a`)

```text
MIT License

Copyright (c) 2015-2026 Clipy Project

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 2. Muesli-HQ/muesli (`MIT`)

Repository: https://github.com/Muesli-HQ/muesli  
Pinned Commit: `51bf2884d7af522eb5e5906a6e92127153ea5c5c` (`main`, post-`v0.8.7`)  
Adapted Source Files:
- `native/MuesliNative/Sources/MuesliNativeApp/ApplicationTermination.swift`
- `native/MuesliNative/Sources/MuesliNativeApp/ShutdownDeadline.swift`
- `scripts/test_application_termination.sh` & `scripts/fixtures/application_termination_probe.swift`
- `native/MuesliNative/Sources/AudioGraphExceptionBridge/AudioGraphExceptionBridge.m` (& `.h`)
- `native/MuesliNative/Sources/MuesliNativeApp/AudioDuckingController.swift`
- `native/MuesliNative/Sources/MuesliNativeApp/AudioRouteController.swift`
- `native/MuesliNative/Sources/MuesliNativeApp/HotkeyShortcutRecorder.swift` (`HotkeyShortcutCaptureState`)
- `native/MuesliNative/Sources/MuesliNativeApp/PasteShortcut.swift` (`PasteKeyboardLayout` reference)
- `scripts/build_native_app.sh` & `scripts/verify_signed_cloud_entitlements.sh` (verification checks only)

```text
MIT License

Copyright (c) 2026 Pranav Hari

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 3. humanitas-labs/parrot (`MIT`)

Repository: https://github.com/humanitas-labs/parrot  
Pinned Release / Commit: `v0.2.4` (`473bdee11c017cac084af24d63381207d7a3437b`)  
Adapted Source Files:
- `Sources/ParrotCore/Audio/AudioCapture.swift` (`WAVWriter`, `firstNonZeroFrame`)
- `Sources/ParrotCore/Audio/InputDevice.swift`
- `Sources/ParrotCore/Audio/HALInput.swift` (`DeviceWatcher`, `HALInput.classify`)
- `Sources/ParrotCore/Audio/HostClock.swift`
- `Sources/ParrotCore/Audio/CaptureBuffer.swift` (`Stats` fields only)
- `Sources/ParrotCore/Audio/SilenceTrimmer.swift` (RMS energy calculation)
- `Sources/ParrotApp/App/Permissions.swift` (pre-`v0.2.4`: `Sources/ParrotCore/App/Permissions.swift`)
- `Sources/ParrotApp/App/LatencyLog.swift` (pre-`v0.2.4`: `Sources/ParrotCore/App/LatencyLog.swift`)

```text
MIT License

Copyright (c) 2026 Humanitas Labs

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 4. kitlangton/Hex (`MIT`)

Repository: https://github.com/kitlangton/Hex  
Pinned Commit: `3e300721b8784ea19ede0359d8fbcca94cfb6a04` (`main`, archived)  
Adapted Source Files:
- `HexCore/Sources/HexCore/Logic/HotKeyProcessor.swift`
- `HexCore/Sources/HexCore/Models/HotKey.swift` (`DeviceModifierMask`)
- `Hex/Clients/KeyEventMonitorClient.swift` (`updateFnStateIfNeeded`, `inputMonitoringProvenByEvents`, wake observer pattern)

```text
MIT License

Copyright (c) 2025 Kit Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 5. opennookorg/betterwispr (`Apache-2.0`)

Repository: https://github.com/opennookorg/betterwispr  
Pinned Commit: `1fe15a50a296dee2cc6d35a8c1dc070680859723` (`main`, post-`v0.1.6`)  
Adapted Source Files:
- `Sources/BetterWispr/App/CapsuleController.swift` (`RecordingPanel`, `screenIndex`)
- `Sources/BetterWispr/Features/Recording/CapsuleView.swift` (`AccessibilityNotification.Announcement`, `ReduceTransparency`, `TimelineView`, `Canvas` waveform)
- `Sources/BetterWisprCore/Audio/AudioInputs.swift` (`isPrivateAggregate`, `AudioInputObserver`)
- `Sources/BetterWispr/Features/Insights/InsightsView.swift` (`AppRow` bundle-ID icon lookup, `ViewThatFits` numeric tile layout)

```text
Copyright 2026 Kartik Labhshetwar

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
```

### Apache-2.0 Section 4 Modification & Notice Compliance
- **Section 4(a)**: Full Apache-2.0 license text / reference preserved above and in adapted file headers.
- **Section 4(b) — Prominent Notice of Changed Files**: All code adapted from `opennookorg/betterwispr` was substantially modified for VoiceDraft as follows:
  1. Replaced the fixed `440×240` `CapsuleController` panel, `ignoresMouseEvents` toggle, and global `.mouseMoved` monitor with a tight-frame `NSPanel` (`setFrame`) and custom `hitTest` pass-through (`DictationHUDPanel.swift`).
  2. Applied VoiceDraft Navy `#101E38` and WCAG 2.1 AA contrast tokens, `20`-bar `97.5pt` waveform geometry, `20–30Hz` update throttle, and default-hidden idle HUD behavior (`WaveformView.swift`, `Theme.swift`).
  3. Removed `unpastedCard` silent clipboard fallback, `GlobalShortcut`, `MediaPauser`, `SystemAudioTap`, and `1s` `OnboardingView` permission polling.
  4. Extracted `AudioInputs` (`isPrivateAggregate`, `AudioInputObserver`) into `DictationAudioEngine.swift` & `SystemAudioController.swift`, `AppRow` icon lookup into `AppPickerPopover.swift`, and `InsightsView` `ViewThatFits`/`.numericText()`/`.monospacedDigit()` micro-patterns into `ContentView.swift`, under Swift 6 strict concurrency (`Sendable`).
- **Section 4(d)**: Verified upstream repository contains no `NOTICE` file at `1fe15a50a296dee2cc6d35a8c1dc070680859723`.

---

## 6. sindresorhus/KeyboardShortcuts (`MIT`)

Repository: https://github.com/sindresorhus/KeyboardShortcuts  
Pinned Release / Commit: `3.1.0` (`772133d9dbe800fdac0473226822994c5c162c58`)  
Adapted Source Files:
- `Sources/KeyboardShortcuts/HotKey.swift` (`systemShortcuts` / `CopySymbolicHotKeys`, `removingSynthesizedFunctionModifier`)
- `Sources/KeyboardShortcuts/RecorderCocoa.swift` (resign-key cancel & pause-while-recording lifecycle)

```text
MIT License

Copyright (c) Sindre Sorhus <sindresorhus@gmail.com> (https://sindresorhus.com)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 7. Starmel/OpenSuperWhisper (`MIT`)

Repository: https://github.com/Starmel/OpenSuperWhisper  
Pinned Commit: `c8e6fe79d6851078940f459ab7dbc8ee39e2a97d` (`develop`)  
Adapted Source Files:
- `OpenSuperWhisper/Utils/FocusUtils.swift` (`AXUIElementSetMessagingTimeout` on system/focused element, `isValidCaretRect`, `convertAXPointToCocoa`, `frameIndex`)
- `Scripts/manage_keyboard_layouts.sh` (test-only `EXP-03` TIS layout switching harness)

```text
MIT License

Copyright (c) 2024 OpenSuperWhisper

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 8. Shared SwiftPM Dependencies (`Apache-2.0` / `MIT`)

The versions and revisions for the combined dependency graph appear in the SwiftPM table above.

```text
FluidAudio — Apache-2.0 (https://github.com/FluidInference/FluidAudio)
EventSource — MIT (https://github.com/mattt/EventSource)
swift-asn1 — Apache-2.0 (https://github.com/apple/swift-asn1)
swift-collections — Apache-2.0 WITH Swift-exception (https://github.com/apple/swift-collections)
swift-crypto — Apache-2.0 (https://github.com/apple/swift-crypto)
swift-huggingface — Apache-2.0 (https://github.com/huggingface/swift-huggingface)
swift-jinja — Apache-2.0 (https://github.com/huggingface/swift-jinja)
swift-transformers — Apache-2.0 (https://github.com/huggingface/swift-transformers)
yyjson — MIT (https://github.com/ibireme/yyjson)
```

### EventSource (`EventSource/LICENSE.md`)

```text
Copyright 2025 Mattt (https://mat.tt)

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the "Software"),
to deal in the Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```

### SwiftASN1 (`swift-asn1/NOTICE.txt`)

```text
                            The SwiftASN1 Project
                            =====================

Please visit the SwiftASN1 web site for more information:

  * https://github.com/apple/swift-asn1

Copyright 2022 The SwiftASN1 Project

The SwiftASN1 Project licenses this file to you under the Apache License,
version 2.0 (the "License"); you may not use this file except in compliance
with the License. You may obtain a copy of the License at:

  https://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
License for the specific language governing permissions and limitations
under the License.

Also, please refer to each LICENSE.txt file, which is located in
the 'license' directory of the distribution file, for the license terms of the
components that this product depends on.

---

This product contains derivations of various scripts from SwiftNIO.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-nio

---

This product contains derivations of various scripts from Swift OpenAPI Generator.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-openapi-generator
```

### SwiftCrypto (`swift-crypto/NOTICE.txt`)

```text
                            The SwiftCrypto Project
                            =======================

Please visit the SwiftCrypto web site for more information:

  * https://github.com/apple/swift-crypto

Copyright 2019 The SwiftCrypto Project

The SwiftCrypto Project licenses this file to you under the Apache License,
version 2.0 (the "License"); you may not use this file except in compliance
with the License. You may obtain a copy of the License at:

  https://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
License for the specific language governing permissions and limitations
under the License.

Also, please refer to each LICENSE.<component>.txt file, which is located in
the 'license' directory of the distribution file, for the license terms of the
components that this product depends on.

-------------------------------------------------------------------------------

This product contains test vectors from Google's wycheproof project.

  * LICENSE (Apache License 2.0):
    * https://github.com/C2SP/wycheproof/blob/31387e2cd596587c859c611027b6a44d2e2b65ff/LICENSE
  * HOMEPAGE:
    * https://github.com/google/wycheproof

---

This product contains a derivation of various files from SwiftNIO.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-nio
```

---

## 9. Neywa-Labs/mlx-audio-swift (`MIT`)

```text
MIT License

Copyright (c) 2025 Prince Canuma

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 10. ml-explore/mlx-swift (`MIT`)

```text
MIT License

Copyright (c) 2023 ml-explore

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Apple MLX (`mlx-swift/Source/Cmlx/mlx/LICENSE`)

```text
MIT License

Copyright © 2023 Apple Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### nlohmann/json (`mlx-swift/Source/Cmlx/json/LICENSE.MIT`)

```text
MIT License

Copyright (c) 2013-2022 Niels Lohmann

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### fmt (`mlx-swift/Source/Cmlx/fmt/LICENSE`)

```text
Copyright (c) 2012 - present, Victor Zverovich and {fmt} contributors

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

--- Optional exception to the license ---

As an exception, if, as a result of your compiling your source code, portions
of this Software are embedded into a machine-executable object form of such
source code, you may redistribute such embedded portions in such object form
without including the above copyright and permission notices.
```

---

## 11. facebook/zstd (`BSD-3-Clause`)

```text
BSD License

For Zstandard software

Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

 * Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

 * Neither the name Facebook, nor Meta, nor the names of its contributors may
   be used to endorse or promote products derived from this software without
   specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

---

## 12. ibireme/yyjson (`MIT`)

```text
MIT License

Copyright (c) 2020 YaoYuan <ibireme@gmail.com>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 13. Hugging Face Swift packages and apple/swift-numerics (`Apache-2.0`)

- swift-huggingface — Copyright 2025 Hugging Face SAS.
- swift-transformers — Copyright 2022 Hugging Face SAS.
- The license below also covers swift-asn1, swift-collections and swift-crypto. The Swift Runtime Library Exception applies to swift-numerics and swift-collections.

```text
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

    TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

    1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

    2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

    3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

    4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

    5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

    6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

    7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

    8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

    9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

    END OF TERMS AND CONDITIONS

    APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

    Copyright [yyyy] [name of copyright owner]

    Licensed under the Apache License, Version 2.0 (the "License");
    you may not use this file except in compliance with the License.
    You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

    Unless required by applicable law or agreed to in writing, software
    distributed under the License is distributed on an "AS IS" BASIS,
    WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
    See the License for the specific language governing permissions and
    limitations under the License.



## Runtime Library Exception to the Apache 2.0 License: ##


    As an exception, if you use this Software to compile your source code and
    portions of this Software are embedded into the binary product as a result,
    you may redistribute such product without providing attribution as would
    otherwise be required by Sections 4(a), 4(b) and 4(d) of the License.
```
