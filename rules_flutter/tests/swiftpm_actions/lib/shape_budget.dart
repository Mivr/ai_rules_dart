/// The first measurement of the actions of `e2e/ios_spm_model`'s `//:app` (`-c dbg --ios_multi_cpus=sim_arm64`,
/// the app's configuration only), per mnemonic, from `actions_check shape --write=true`. A count more than 5 %
/// from it, up or down, fails `actions_check shape`; change the number in the commit that changes the build.
/// `e2e/ios_spm_model/actions_budget.txt` is a different, looser bound (an upper one for seven mnemonics).
library;

/// `Mnemonic count` lines.
const String shapeBudget = '''
Action 1
AppleBundleVersion 1
AssetCatalogCompile 1
BundleApp 1
CompileRootInfoPlist 1
CppArchive 21
CppCompile 9
CppModuleMap 34
CreateCombinedDossierZip 1
DartImportCheck 1
DartKernel 9
DartKernelLink 1
DartOutlineStable 8
DartPatchSnapshot 2
FileWrite 68
FlutterAssets 1
FlutterIOSDebugAssets 1
FlutterIOSStubDylib 1
FlutterPlistMerge 1
GenerateCodesigningDossier 1
Genrule 2
ImportedDynamicFrameworkProcessor 2
ObjcCompile 147
ObjcLink 1
ProcessAndSign 1
ProcessDEREntitlements 1
ProcessEntitlementsFiles 1
ProcessSimulatorEntitlementsFile 1
RepoMappingManifest 1
RunfilesTree 1
SolibSymlink 2
SourceSymlinkManifest 1
StoryboardCompile 2
StoryboardLink 2
SwiftCompile 4
SwiftCompileModuleInterface 22
SwiftDumpAST 4
SwiftPrecompileCModule 304
SwiftStdlibCopy 1
Symlink 20
SymlinkTree 1
TemplateExpand 2
TranslateBuildInfo 4
''';
