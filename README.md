**# M1P Control**



M1P Control is a Flutter-based Android application for connecting to and controlling MOKO Bluetooth Low Energy (BLE) tags. The application supports remote LED and buzzer activation, allowing users to locate tagged assets using visual and audible alerts.



The application implements MK Sensor and BeaconX Pro communication protocols based on MOKO's official Android SDKs.



**## Features**



\- BLE device scanning and discovery

\- Device connection using MAC address

\- Automatic detection of MOKO device protocols

\- Password-based and AES-128 authentication

\- LED and buzzer control

\- Configurable alert duration, interval and buzzer frequency

\- Simultaneous LED and buzzer activation

\- Real-time countdown and progress indicator

\- RSSI-based device sorting and proximity filtering

\- Automatic reconnection and connection retry handling

\- Persistent device settings

\- Bluetooth communication logs with copy functionality



**## Supported Devices**



| Device Family | Example Device | Authentication |

|---|---|---|

| MK Sensor | M1P LED Tag | Password-based authentication |

| BeaconX Pro | M7 Card | AES-128 challenge-response authentication |



**## Application Modules**



**### Device Discovery**



Scans nearby BLE devices and filters supported beacon advertisements. Discovered devices are sorted based on RSSI, with proximity-based filtering and signal smoothing.



**### Device Connection**



Supports direct connection using a MAC address or device selection from the scan results.



\- MAC address validation

\- BLE service and characteristic discovery

\- Automatic protocol detection

\- MTU configuration

\- High connection priority

\- Characteristic notifications

\- Connection retry handling



**### Device Authentication**



Implements two authentication mechanisms depending on the connected device family.



\- \*\*MK Sensor:\*\* Direct password authentication.

\- \*\*BeaconX Pro:\*\* AES-128 challenge-response authentication.



**### LED and Buzzer Control**



Provides configurable controls for locating tagged assets.



| Parameter | Supported Configuration |

|---|---|

| Alert Duration | 1–600 seconds |

| Alert Interval | 100–10,000 ms |

| Speed Presets | Fast, Normal, Slow |

| Buzzer Frequency | 4000 Hz / 4500 Hz on supported devices |

| Alert Modes | LED, Buzzer, LED + Buzzer |



The control screen includes a countdown timer and progress indicator for active alerts.



**### Connection Management**



Handles unexpected BLE disconnections through automatic reconnection and re-authentication. Commands initiated during reconnection wait for the connection to be restored.



**### Bluetooth Logging**



Records BLE communication, transmitted commands, received responses, authentication status and connection events for debugging.



**## BLE Communication Protocols**



The application implements device-specific BLE commands based on MOKO's Android SDKs.



| Protocol | Operation | Command Prefix |

|---|---|---|

| MK Sensor | LED | `EA 01 61 05 03` |

| MK Sensor | Buzzer | `EA 01 62 05 0E` |

| BeaconX Pro | LED | `EA 71 00 05 03` |

| BeaconX Pro | Buzzer | `EA 72 00 06 0F A0` |



Command payloads are generated dynamically based on the configured alert duration and interval.



**## Local Storage**



Shared Preferences is used to retain device information and control settings across application sessions.



\- Device MAC address

\- Device password

\- LED duration and interval

\- Buzzer duration and interval



**## Tech Stack**



| Technology | Purpose |

|---|---|

| Flutter | Mobile application development |

| Dart | Programming language |

| Material 3 | User interface |

| flutter\_blue\_plus (1.36) | BLE communication |

| PointyCastle | AES-128 encryption |

| Shared Preferences | Local storage |

| Android | Target platform |



**## Project Structure**



&#x20;   lib/

&#x20;   ├── main.dart

&#x20;   ├── tag\_link.dart

&#x20;   ├── scan\_screen.dart

&#x20;   ├── control\_screen.dart

&#x20;   └── tag\_controller.dart



&#x20;   android/

&#x20;   pubspec.yaml

&#x20;   README.md



**### Core Implementation**



\- `main.dart` — Application UI, session management, device scanning, alert controls and automatic reconnection.

\- `tag\_link.dart` — BLE communication, device authentication, protocol detection and command handling.



The remaining Dart files contain earlier implementations retained for reference.



**## Getting Started**



**### Prerequisites**



\- Flutter SDK

\- Android SDK

\- Android device with BLE support

\- Compatible MOKO BLE tag

\- USB debugging enabled



**### Installation**



Install the required dependencies:



&#x20;   flutter pub get



Connect an Android device and run:



&#x20;   flutter run



Grant the required Bluetooth and location permissions when prompted.



**### Build**



Generate a release APK:



&#x20;   flutter build apk --release



**## Applications**



\- Indoor asset tracking

\- Warehouse inventory management

\- Equipment identification

\- Industrial asset management

\- BLE-based proximity detection

\- Item location using visual and audible alerts



**## References**



\- MOKO MK Sensor Android SDK

\- MOKO BeaconX Pro Android SDK

\- Flutter Blue Plus

\- PointyCastle

