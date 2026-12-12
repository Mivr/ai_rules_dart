"""The golden model of the pin tool, copied by pin_golden_bzl_gen."""
PIN_GOLDEN_JSON = r"""
{
 "inputs": {
  "Package.resolved": "sha256:f22398ae184ceb94a6d2b1cf0e7af25beb8c8bd8abff4a526cbe4754cc44ac01",
  "host_inputs": {
   "env": [],
   "files": {}
  },
  "manifests": {
   "flutter_pub:fake_plugin/ios/fake_plugin/Package.swift": "sha256:6efdced49d44dc47eaab95453df6f1d217fdf97109a8b3c29251d9108afbb73c"
  }
 },
 "overlap_unchecked": [],
 "packages": {
  "liba": {
   "default_localization": "en",
   "name": "LibA",
   "products": {
    "LibA": [
     "LibA"
    ]
   },
   "source": {
    "archive": "https://github.com/example/LibA/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz",
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "sha256": "a82003be9cb97f2a2a6bb4bae6ffe78f8e6b3fb287d038e459aea415fdac4ef1",
    "url": "https://github.com/example/LibA.git",
    "version": "1.2.3"
   },
   "targets": {
    "LibA": {
     "c99name": "LibA",
     "deps": [
      {
       "target": "LibACore"
      },
      {
       "package": "libb",
       "product": "LibB",
       "when": {
        "platforms": [
         "ios"
        ]
       }
      }
     ],
     "kind": "clang",
     "module_map": {
      "umbrella": "include/LibA.h"
     },
     "path": "Sources/LibA",
     "public_header_files": [
      "Extra/Other.h",
      "LibA.h"
     ],
     "public_headers": "include",
     "resources": [
      {
       "localization": "Base",
       "path": "Resources/Intro.txt",
       "rule": "process"
      },
      {
       "path": "Resources/PrivacyInfo.xcprivacy",
       "rule": "process"
      },
      {
       "localization": "de",
       "path": "Resources/de.lproj/Localizable.strings",
       "rule": "process"
      }
     ],
     "settings": [
      {
       "kind": "define",
       "name": "FOO",
       "tool": "c",
       "value": "1",
       "when": {
        "platforms": [
         "ios"
        ]
       }
      },
      {
       "kind": "define",
       "name": "BAR",
       "tool": "c"
      },
      {
       "kind": "header_search_path",
       "path": "../shared",
       "tool": "c"
      },
      {
       "kind": "linked_framework",
       "name": "UIKit",
       "tool": "linker"
      }
     ],
     "sources": [
      "a.m",
      "b.m"
     ]
    },
    "LibACore": {
     "c99name": "LibACore",
     "deps": [],
     "kind": "swift",
     "path": "Sources/LibACore",
     "resources": [],
     "settings": [],
     "sources": [
      "Core.swift"
     ]
    }
   },
   "traits": [
    "Extra"
   ]
  },
  "libb": {
   "name": "LibB",
   "products": {
    "LibB": [
     "LibBBinary"
    ]
   },
   "source": {
    "archive": "https://github.com/example/LibB/archive/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.tar.gz",
    "revision": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "sha256": "bd5c5fa23ff71ccb8e2f39db8334546f7de687a287ec60aa9eb33b9a8eec6800",
    "url": "https://github.com/example/LibB",
    "version": "0.4.0"
   },
   "targets": {
    "LibBBinary": {
     "checksum": "0123456789abcdef",
     "kind": "binary",
     "url": "https://example.com/LibB.xcframework.zip"
    }
   },
   "traits": []
  }
 },
 "plugins": {
  "fake_plugin": {
   "products": [
    {
     "name": "LibA",
     "package": "liba"
    }
   ]
  }
 },
 "roots": {
  "flutter_pub:fake_plugin": "ios/fake_plugin"
 },
 "schema": 1,
 "sdk_aliases": {},
 "toolchain": {
  "manifest_choice": {
   "liba": "Package@swift-6.2.swift"
  },
  "swift": "6.4.2"
 }
}
"""
