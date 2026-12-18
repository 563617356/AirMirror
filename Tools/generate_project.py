#!/usr/bin/env python3
"""Generate a minimal dependency-free Xcode project for the AirMirror probe."""
import pathlib, hashlib, json

root = pathlib.Path(__file__).resolve().parents[1]
project = root / 'AirMirror.xcodeproj'
project.mkdir(exist_ok=True)

def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()

def q(value):
    return json.dumps(str(value))

objects = []

def add(key, value):
    objects.append(f'{uid(key)} = {{ {value} }};')
    return uid(key)

sources = sorted(root.glob('App/*.swift'))
refs = []
builds = []
for path in sources:
    relative = str(path.relative_to(root)).replace('\\', '/')
    ref = add('ref:' + relative,
              f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    builds.append(add('build:' + relative, f'isa = PBXBuildFile; fileRef = {ref};'))

info_path = 'App/Info.plist'
info_ref = add('ref:' + info_path,
               f'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = {q(info_path)}; sourceTree = "<group>";')
refs.append(info_ref)

icon_path = 'App/Assets.xcassets/AppIcon.appiconset/AppIcon.png'
icon_ref = add('ref:icon',
               f'isa = PBXFileReference; lastKnownFileType = image.png; path = {q(icon_path)}; sourceTree = "<group>";')
refs.append(icon_ref)
icon_build = add('build:icon', f'isa = PBXBuildFile; fileRef = {uid("ref:icon")};')

product = add('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = AirMirror.app; sourceTree = BUILT_PRODUCTS_DIR;')

main_group = add('group:main', f'isa = PBXGroup; children = ({",".join(refs)}); sourceTree = "<group>";')
products_group = add('group:products', f'isa = PBXGroup; children = ({uid("product")}); name = Products; sourceTree = "<group>";')
root_group = add('group:root', f'isa = PBXGroup; children = ({uid("group:main")}, {uid("group:products")}); sourceTree = "<group>";')

target = add('target', (
    'isa = PBXNativeTarget; '
    f'buildConfigurationList = {uid("configlist")}; '
    f'buildPhases = ({uid("phase:sources")}, {uid("phase:resources")}, {uid("phase:frameworks")}); '
    f'buildRules = (); dependencies = (); name = AirMirror; '
    f'productName = AirMirror; productReference = {uid("product")}; productType = "com.apple.product-type.application";'
))

add('phase:sources', f'isa = PBXSourcesBuildPhase; files = ({",".join(builds)}); runOnlyForDeploymentPostprocessing = 0;')
add('phase:resources', f'isa = PBXResourcesBuildPhase; files = ({uid("build:icon")}); runOnlyForDeploymentPostprocessing = 0;')
add('phase:frameworks', 'isa = PBXFrameworksBuildPhase; files = (); runOnlyForDeploymentPostprocessing = 0;')

def build_settings(is_debug):
    parts = [
        'ALWAYS_SEARCH_USER_PATHS = NO;',
        'CLANG_ENABLE_MODULES = YES;',
        'CLANG_ENABLE_OBJC_ARC = YES;',
        'CODE_SIGNING_ALLOWED = NO;',
        f'DEBUG_INFORMATION_FORMAT = {"dwarf" if is_debug else "dwarf-with-dsym"};',
        'ENABLE_PREVIEWS = YES;',
        f'GCC_OPTIMIZATION_LEVEL = {"0" if is_debug else "s"};',
        'IPHONEOS_DEPLOYMENT_TARGET = 16.0;',
        'ONLY_ACTIVE_ARCH = NO;',
        f'PRODUCT_BUNDLE_IDENTIFIER = {q(__import__("os").environ.get("AIRMIRROR_BUNDLE_ID", "com.opminiscreen.airmirror"))};',
        'PRODUCT_NAME = AirMirror;',
        f'SWIFT_OPTIMIZATION_LEVEL = {"-Onone" if is_debug else "-O"};',
        f'INFOPLIST_FILE = {q(info_path)};',
        'GENERATE_INFOPLIST_FILE = NO;',
        'SWIFT_VERSION = 5.0;',
        'SDKROOT = iphoneos;',
        'TARGETED_DEVICE_FAMILY = "1,2";',
        'ARCHS = arm64;',
        'SUPPORTED_PLATFORMS = iphoneos;'
    ]
    if is_debug:
        parts.append('SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;')
    return ' '.join(parts)

debug = add('config:debug', f'isa = PBXBuildConfiguration; buildSettings = {{ {build_settings(True)} }}; name = Debug;')
release = add('config:release', f'isa = PBXBuildConfiguration; buildSettings = {{ {build_settings(False)} }}; name = Release;')
add('configlist', f'isa = PBXConfigurationList; buildConfigurations = ({uid("config:debug")}, {uid("config:release")}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')

project_debug = add('project:config:debug', f'isa = PBXBuildConfiguration; buildSettings = {{ {build_settings(True)} }}; name = Debug;')
project_release = add('project:config:release', f'isa = PBXBuildConfiguration; buildSettings = {{ {build_settings(False)} }}; name = Release;')
add('project:configlist', f'isa = PBXConfigurationList; buildConfigurations = ({uid("project:config:debug")}, {uid("project:config:release")}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')

add('project:main', (
    'isa = PBXProject; attributes = { LastUpgradeCheck = 1600; }; '
    f'buildConfigurationList = {uid("project:configlist")}; '
    'compatibilityVersion = "Xcode 14.0"; '
    'developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); '
    f'mainGroup = {uid("group:root")}; '
    f'productRefGroup = {uid("group:products")}; '
    f'projectDirPath = ""; projectRoot = ""; targets = ({uid("target")});'
))

pbx = '\n'.join(objects)
contents = f'''// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{}};
	objectVersion = 56;
	objects = {{
{pbx}
	}};
	rootObject = {uid("project:main")};
}}
'''
(project / 'project.pbxproj').write_text(contents, encoding='utf-8')
print('generated', project / 'project.pbxproj')
