"""The model of `firebase_core`'s closure, written by `generate_fixture.py` from `docs/swiftpm-model-data/`.

Source file names, revisions and archive digests are made up (see the generator); the rest is what
`dump-package` and `describe` reported."""

visibility(["//tests/swiftpm_model/..."])

FIREBASE_CORE_MODEL_JSON = """{
 "inputs": {
  "Package.resolved": "sha256:0000000000000000000000000000000000000000000000000000000000000000",
  "host_inputs": {
   "env": [],
   "files": {}
  },
  "manifests": {
   "flutter_pub:firebase_core/ios/firebase_core/Package.swift": "sha256:0000000000000000000000000000000000000000000000000000000000000000"
  }
 },
 "overlap_unchecked": [],
 "packages": {
  "firebase-ios-sdk": {
   "name": "Firebase",
   "products": {
    "FirebaseCore": [
     "FirebaseCore"
    ],
    "FirebaseInstallations": [
     "FirebaseInstallations"
    ]
   },
   "source": {
    "archive": "https://github.com/firebase/firebase-ios-sdk/archive/dc6dfd442b1f0000000000000000000000000000.tar.gz",
    "revision": "dc6dfd442b1f0000000000000000000000000000",
    "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
    "url": "https://github.com/firebase/firebase-ios-sdk",
    "version": "13.1.1"
   },
   "targets": {
    "Firebase": {
     "c99name": "Firebase",
     "deps": [],
     "kind": "clang",
     "path": "CoreOnly/Sources",
     "public_header_files": [
      "Firebase_0.h",
      "Firebase_1.h"
     ],
     "public_headers": "./",
     "resources": [],
     "settings": [],
     "sources": [
      "Firebase_0.m"
     ]
    },
    "FirebaseCore": {
     "c99name": "FirebaseCore",
     "deps": [
      {
       "target": "Firebase"
      },
      {
       "target": "FirebaseCoreInternal"
      },
      {
       "package": "googleutilities",
       "product": "GULEnvironment"
      },
      {
       "package": "googleutilities",
       "product": "GULLogger"
      }
     ],
     "kind": "clang",
     "path": "FirebaseCore/Sources",
     "public_header_files": [
      "FirebaseCore_0.h",
      "FirebaseCore_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../..",
       "tool": "c"
      },
      {
       "kind": "define",
       "name": "Firebase_VERSION",
       "tool": "c",
       "value": "13.1.1"
      },
      {
       "kind": "linked_framework",
       "name": "UIKit",
       "tool": "linker",
       "when": {
        "platforms": [
         "ios",
         "maccatalyst",
         "tvos"
        ]
       }
      },
      {
       "kind": "linked_framework",
       "name": "AppKit",
       "tool": "linker",
       "when": {
        "platforms": [
         "macos"
        ]
       }
      }
     ],
     "sources": [
      "FirebaseCore_0.m",
      "FirebaseCore_1.m",
      "FirebaseCore_2.m",
      "FirebaseCore_3.m",
      "FirebaseCore_4.m",
      "FirebaseCore_5.m",
      "FirebaseCore_6.m",
      "FirebaseCore_7.m",
      "FirebaseCore_8.m",
      "FirebaseCore_9.m",
      "FirebaseCore_10.m",
      "FirebaseCore_11.m",
      "FirebaseCore_12.m",
      "FirebaseCore_13.m"
     ]
    },
    "FirebaseCoreInternal": {
     "c99name": "FirebaseCoreInternal",
     "deps": [
      {
       "package": "googleutilities",
       "product": "GULNSData"
      }
     ],
     "kind": "swift",
     "path": "FirebaseCore/Internal/Sources",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [],
     "sources": [
      "FirebaseCoreInternal_0.swift",
      "FirebaseCoreInternal_1.swift",
      "FirebaseCoreInternal_2.swift",
      "FirebaseCoreInternal_3.swift",
      "FirebaseCoreInternal_4.swift",
      "FirebaseCoreInternal_5.swift",
      "FirebaseCoreInternal_6.swift",
      "FirebaseCoreInternal_7.swift",
      "FirebaseCoreInternal_8.swift",
      "FirebaseCoreInternal_9.swift",
      "FirebaseCoreInternal_10.swift",
      "FirebaseCoreInternal_11.swift",
      "FirebaseCoreInternal_12.swift"
     ]
    },
    "FirebaseInstallations": {
     "c99name": "FirebaseInstallations",
     "deps": [
      {
       "target": "FirebaseCore"
      },
      {
       "package": "promises",
       "product": "FBLPromises"
      },
      {
       "package": "googleutilities",
       "product": "GULEnvironment"
      },
      {
       "package": "googleutilities",
       "product": "GULUserDefaults"
      }
     ],
     "kind": "clang",
     "path": "FirebaseInstallations/Source/Library",
     "public_header_files": [
      "FirebaseInstallations_0.h",
      "FirebaseInstallations_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../../../",
       "tool": "c"
      },
      {
       "kind": "linked_framework",
       "name": "Security",
       "tool": "linker"
      }
     ],
     "sources": [
      "FirebaseInstallations_0.m",
      "FirebaseInstallations_1.m",
      "FirebaseInstallations_2.m",
      "FirebaseInstallations_3.m",
      "FirebaseInstallations_4.m",
      "FirebaseInstallations_5.m",
      "FirebaseInstallations_6.m",
      "FirebaseInstallations_7.m",
      "FirebaseInstallations_8.m",
      "FirebaseInstallations_9.m",
      "FirebaseInstallations_10.m",
      "FirebaseInstallations_11.m",
      "FirebaseInstallations_12.m",
      "FirebaseInstallations_13.m",
      "FirebaseInstallations_14.m",
      "FirebaseInstallations_15.m",
      "FirebaseInstallations_16.m"
     ]
    }
   },
   "traits": [
    "Firestore"
   ]
  },
  "googleutilities": {
   "name": "GoogleUtilities",
   "products": {
    "GULEnvironment": [
     "GoogleUtilities-Environment"
    ],
    "GULLogger": [
     "GoogleUtilities-Logger"
    ],
    "GULNSData": [
     "GoogleUtilities-NSData"
    ],
    "GULUserDefaults": [
     "GoogleUtilities-UserDefaults"
    ]
   },
   "source": {
    "archive": "https://github.com/google/GoogleUtilities/archive/99383563de980000000000000000000000000000.tar.gz",
    "revision": "99383563de980000000000000000000000000000",
    "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
    "url": "https://github.com/google/GoogleUtilities.git",
    "version": "8.1.6"
   },
   "targets": {
    "GoogleUtilities-Environment": {
     "c99name": "GoogleUtilities_Environment",
     "deps": [
      {
       "target": "third-party-IsAppEncrypted"
      }
     ],
     "kind": "clang",
     "path": "GoogleUtilities/Environment",
     "public_header_files": [
      "GoogleUtilities-Environment_0.h",
      "GoogleUtilities-Environment_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../../",
       "tool": "c"
      }
     ],
     "sources": [
      "GoogleUtilities-Environment_0.m",
      "GoogleUtilities-Environment_1.m",
      "GoogleUtilities-Environment_2.m",
      "GoogleUtilities-Environment_3.m"
     ]
    },
    "GoogleUtilities-Logger": {
     "c99name": "GoogleUtilities_Logger",
     "deps": [
      {
       "target": "GoogleUtilities-Environment"
      }
     ],
     "kind": "clang",
     "path": "GoogleUtilities/Logger",
     "public_header_files": [
      "GoogleUtilities-Logger_0.h",
      "GoogleUtilities-Logger_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../../",
       "tool": "c"
      }
     ],
     "sources": [
      "GoogleUtilities-Logger_0.m"
     ]
    },
    "GoogleUtilities-NSData": {
     "c99name": "GoogleUtilities_NSData",
     "deps": [],
     "kind": "clang",
     "path": "GoogleUtilities/NSData+zlib",
     "public_header_files": [
      "GoogleUtilities-NSData_0.h",
      "GoogleUtilities-NSData_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../..",
       "tool": "c"
      },
      {
       "kind": "linked_library",
       "name": "z",
       "tool": "linker"
      }
     ],
     "sources": [
      "GoogleUtilities-NSData_0.m"
     ]
    },
    "GoogleUtilities-UserDefaults": {
     "c99name": "GoogleUtilities_UserDefaults",
     "deps": [
      {
       "target": "GoogleUtilities-Logger"
      }
     ],
     "kind": "clang",
     "path": "GoogleUtilities/UserDefaults",
     "public_header_files": [
      "GoogleUtilities-UserDefaults_0.h",
      "GoogleUtilities-UserDefaults_1.h"
     ],
     "public_headers": "Public",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../../",
       "tool": "c"
      }
     ],
     "sources": [
      "GoogleUtilities-UserDefaults_0.m"
     ]
    },
    "third-party-IsAppEncrypted": {
     "c99name": "third_party_IsAppEncrypted",
     "deps": [],
     "kind": "clang",
     "path": "third_party/IsAppEncrypted",
     "public_header_files": [
      "third-party-IsAppEncrypted_0.h",
      "third-party-IsAppEncrypted_1.h"
     ],
     "public_headers": "Public",
     "resources": [],
     "settings": [
      {
       "kind": "header_search_path",
       "path": "../../",
       "tool": "c"
      }
     ],
     "sources": [
      "third-party-IsAppEncrypted_0.m"
     ]
    }
   },
   "traits": []
  },
  "promises": {
   "name": "Promises",
   "products": {
    "FBLPromises": [
     "FBLPromises"
    ]
   },
   "source": {
    "archive": "https://github.com/google/promises/archive/f4a19a3c313d0000000000000000000000000000.tar.gz",
    "revision": "f4a19a3c313d0000000000000000000000000000",
    "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
    "url": "https://github.com/google/promises.git",
    "version": "2.4.1"
   },
   "targets": {
    "FBLPromises": {
     "c99name": "FBLPromises",
     "deps": [],
     "kind": "clang",
     "path": "Sources/FBLPromises",
     "public_header_files": [
      "FBLPromises_0.h",
      "FBLPromises_1.h"
     ],
     "public_headers": "include",
     "resources": [
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      }
     ],
     "settings": [],
     "sources": [
      "FBLPromises_0.m",
      "FBLPromises_1.m",
      "FBLPromises_2.m",
      "FBLPromises_3.m",
      "FBLPromises_4.m",
      "FBLPromises_5.m",
      "FBLPromises_6.m",
      "FBLPromises_7.m",
      "FBLPromises_8.m",
      "FBLPromises_9.m",
      "FBLPromises_10.m",
      "FBLPromises_11.m",
      "FBLPromises_12.m",
      "FBLPromises_13.m",
      "FBLPromises_14.m",
      "FBLPromises_15.m",
      "FBLPromises_16.m",
      "FBLPromises_17.m",
      "FBLPromises_18.m"
     ]
    }
   },
   "traits": []
  }
 },
 "plugins": {
  "firebase_core": {
   "products": [
    {
     "name": "FirebaseCore",
     "package": "firebase-ios-sdk"
    },
    {
     "name": "FirebaseInstallations",
     "package": "firebase-ios-sdk"
    }
   ]
  }
 },
 "roots": {
  "flutter_pub:firebase_core": "ios/firebase_core"
 },
 "schema": 1,
 "sdk_aliases": {},
 "toolchain": {
  "manifest_choice": {},
  "swift": "6.4.2"
 }
}"""
