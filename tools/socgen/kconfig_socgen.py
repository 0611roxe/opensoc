#!/usr/bin/env python3
"""Offline Kconfig terminal frontend for OpenSoC."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
ROOT = Path(__file__).resolve().parents[2]
KCONFIG = ROOT / 'soc' / 'kconfig' / 'Kconfig'
DEFCONFIG_DIR = ROOT / 'soc' / 'kconfig' / 'defconfigs'
VENDOR_DIR = ROOT / 'tools' / 'socgen' / 'vendor' / 'kconfiglib'
DEFAULT_CONFIG = ROOT / 'build' / 'socgen' / 'kconfig' / '.config'
DEFAULT_PROJECT = ROOT / 'build' / 'socgen' / 'kconfig' / 'project.yaml'
SOCGEN = ROOT / 'tools' / 'socgen' / 'socgen.rb'
FRONTEND_VERSION = '4'
KCONFIGLIB_VERSION = '14.1.0'
KCONFIGLIB_VERSION_TUPLE = (14, 1, 0)
sys.path.insert(0, str(VENDOR_DIR))
import kconfiglib
DEFCONFIGS = ('project',)
PROJECT_TOOL_INPUTS = tuple((ROOT / 'tools' / 'socgen' / name for name in ('socgen.rb', 'lib/cli/project.rb', 'lib/project/project_template.rb', 'lib/project/project_resolver.rb', 'lib/project/project_model.rb', 'lib/project/project_schema_validator.rb', 'lib/catalog/catalog_loader.rb', 'lib/project/platform_profile_loader.rb', 'lib/project/platform_profile_validator.rb', 'lib/catalog/source_bundle_loader.rb', 'lib/catalog/core_catalog_loader.rb', 'lib/project/address_allocator.rb', 'lib/project/interrupt_allocator.rb'))) + (ROOT / 'soc' / 'project_schema.yaml', ROOT / 'soc' / 'source_bundles.yaml', ROOT / 'soc' / 'platform_profiles' / 'profile_schema.yaml', ROOT / 'soc' / 'catalog' / 'core_schema.yaml') + tuple(sorted((ROOT / 'soc' / 'catalog' / 'cores').glob('*.yaml')))
PLATFORM_TOOL_INPUTS = (tuple(sorted((ROOT / 'tools/platforms').rglob('*.rb'))) +
                        tuple(sorted((ROOT / 'soc/platform_profiles').glob('*.yaml'))))
FRONTEND_INPUTS = (KCONFIG, Path(__file__).resolve(), VENDOR_DIR / 'kconfiglib.py', VENDOR_DIR / 'menuconfig.py', VENDOR_DIR / 'defconfig.py', VENDOR_DIR / 'olddefconfig.py', VENDOR_DIR / 'savedefconfig.py', VENDOR_DIR / 'LICENSE.txt') + tuple(sorted(DEFCONFIG_DIR.glob('*_defconfig'))) + PROJECT_TOOL_INPUTS + PLATFORM_TOOL_INPUTS

class FrontendError(RuntimeError):
    pass

def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()

def relative(path):
    return Path(path).resolve().relative_to(ROOT).as_posix()

def new_kconfig():
    if not KCONFIG.is_file():
        raise FrontendError('install a platform input package containing soc/kconfig/Kconfig first')
    if kconfiglib.VERSION != KCONFIGLIB_VERSION_TUPLE:
        raise FrontendError(
            "Kconfiglib version mismatch: expected {}, got {}".format(
                KCONFIGLIB_VERSION, ".".join(str(part) for part in kconfiglib.VERSION)
            )
        )
    os.environ["srctree"] = str(ROOT)
    kconf = kconfiglib.Kconfig(str(KCONFIG), warn=True, suppress_traceback=True)
    kconf.warn_to_stderr = False
    kconf.warn_assign_undef = True
    kconf.enable_override_warnings()
    kconf.enable_redun_warnings()
    return kconf

def load_selection(config_path):
    config_path = Path(config_path).resolve()
    if not config_path.is_file():
        raise FrontendError('configuration does not exist: {}'.format(config_path))
    kconf = new_kconfig()
    kconf.load_config(str(config_path))
    if kconf.warnings:
        raise FrontendError('Kconfig warnings: {}'.format(' | '.join(kconf.warnings)))
    mode = kconf.syms['OCN_CONFIG_MODE'].str_value
    uart_count = int(kconf.syms['OCN_PROJECT_UART_COUNT'].str_value)
    data_width = int(kconf.syms['OCN_PROJECT_DATA_WIDTH'].str_value)
    selection = {
        'mode': mode,
        'name': kconf.syms['OCN_PROJECT_NAME'].str_value,
        'base_profile': 'project_base',
        'core_provider': kconf.syms['OCN_PROJECT_CORE_PROVIDER'].str_value,
        'data_width': data_width,
        'id_width': int(kconf.syms['OCN_PROJECT_ID_WIDTH'].str_value),
        'apb_protocol': kconf.syms['OCN_PROJECT_APB_PROTOCOL'].str_value,
        'uart_count': uart_count,
        'clint': True,
        'plic': True,
        'cdc_policy': kconf.syms['OCN_PROJECT_CDC_POLICY'].str_value,
        'allocation_policy': kconf.syms['OCN_PROJECT_ALLOCATION_POLICY'].str_value,
    }
    if not 1 <= uart_count <= 4:
        raise FrontendError('UART count is outside 1..4')
    return (kconf, selection)

def project_document(selection):
    command = [
        'ruby', '-rjson', '-r./tools/socgen/lib/project/project_template', '-e',
        'begin; s = JSON.parse(ARGV.fetch(1)); '
        'puts JSON.generate(SocgenProjectTemplate.build(root: ARGV.fetch(0), '
        'name: s.fetch("name"), profile: s.fetch("base_profile"), '
        'provider: s.fetch("core_provider"), options: s)); '
        'rescue SocgenDiagnostics::Error => e; warn e.formatted; exit 2; end',
        str(ROOT), json.dumps(selection),
    ]
    result = subprocess.run(command, cwd=ROOT, text=True, capture_output=True)
    if result.returncode:
        raise FrontendError(result.stderr.strip())
    return json.loads(result.stdout)

def project_text(selection):
    return json.dumps(project_document(selection), indent=2, sort_keys=True) + "\n"

def selection_record(config_path, selection):
    record = {
        'project_schema': 2,
        'frontend': 'opensoc-kconfiglib-terminal',
        'frontend_version': FRONTEND_VERSION,
        'kconfiglib_version': KCONFIGLIB_VERSION,
        'configuration_mode': selection['mode'],
        'dotconfig_sha256': sha256(config_path),
        'frontend_inputs': {relative(path): sha256(path) for path in FRONTEND_INPUTS},
    }
    encoded = project_text(selection).encode('utf-8')
    record.update({'profile': selection['base_profile'], 'profile_status': 'CONSTRAINED', 'project_name': selection['name'], 'project_options': {key: selection[key] for key in ('core_provider', 'data_width', 'id_width', 'apb_protocol', 'uart_count', 'clint', 'plic', 'cdc_policy', 'allocation_policy')}, 'project_yaml_sha256': hashlib.sha256(encoded).hexdigest()})
    return record

def run(command, env=None):
    subprocess.run(command, cwd=str(ROOT), env=env, check=True)

def atomic_write(path, text):
    path = Path(path).resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name("{}.tmp.{}".format(path.name, os.getpid()))
    try:
        temporary.write_text(text, encoding="utf-8")
        temporary.replace(path)
    finally:
        if temporary.exists():
            temporary.unlink()

def write_defconfig(name, config_path):
    source = DEFCONFIG_DIR / "{}_defconfig".format(name)
    if not source.is_file():
        raise FrontendError("unknown defconfig {} (expected {})".format(name, source))
    config_path = Path(config_path).resolve()
    config_path.parent.mkdir(parents=True, exist_ok=True)
    kconf = new_kconfig()
    kconf.load_config(str(source))
    if kconf.warnings:
        raise FrontendError("defconfig warnings: {}".format(" | ".join(kconf.warnings)))
    kconf.write_config(str(config_path), save_old=False)
    _, selection = load_selection(config_path)
    print(
        "SOCGEN_KCONFIG_DEFCONFIG_PASS mode={} selection={} config={}".format(
            selection["mode"], selection["name"], config_path
        )
    )

def olddefconfig(config_path):
    config_path = Path(config_path).resolve()
    config_path.parent.mkdir(parents=True, exist_ok=True)
    kconf = new_kconfig()
    if config_path.exists():
        kconf.load_config(str(config_path))
    if kconf.warnings:
        raise FrontendError("olddefconfig warnings: {}".format(" | ".join(kconf.warnings)))
    kconf.write_config(str(config_path))
    _, selection = load_selection(config_path)
    print(
        "SOCGEN_KCONFIG_OLDDEFCONFIG_PASS mode={} selection={} config={}".format(
            selection["mode"], selection["name"], config_path
        )
    )

def menuconfig(config_path):
    config_path = Path(config_path).resolve()
    config_path.parent.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["KCONFIG_CONFIG"] = str(config_path)
    env["srctree"] = str(ROOT)
    env["PYTHONPATH"] = str(VENDOR_DIR) + os.pathsep + env.get("PYTHONPATH", "")
    run([sys.executable, str(VENDOR_DIR / "menuconfig.py"), str(KCONFIG)], env=env)
    _, selection = load_selection(config_path)
    print(
        "SOCGEN_KCONFIG_MENUCONFIG_PASS mode={} selection={} config={}".format(
            selection["mode"], selection["name"], config_path
        )
    )

def materialize_project(config_path, project_out, validate=True):
    _, selection = load_selection(config_path)
    output = Path(project_out).resolve()
    candidate = output.with_name('{}.candidate.{}'.format(output.name, os.getpid()))
    try:
        atomic_write(candidate, project_text(selection))
        if validate:
            run(['ruby', str(SOCGEN), 'validate', '--project', str(candidate)])
        candidate.replace(output)
    finally:
        if candidate.exists():
            candidate.unlink()
    print('SOCGEN_KCONFIG_PROJECT_PASS project={} validated={}'.format(output, 1 if validate else 0))
    return (selection, output)

def resolve(config_path, json_out=None, project_out=None, emit=True):
    _, selection = load_selection(config_path)
    record = selection_record(config_path, selection)
    if project_out:
        _, output = materialize_project(config_path, project_out)
        record["project_output"] = relative(output)
    text = json.dumps(record, indent=2, sort_keys=True) + "\n"
    if json_out:
        output = Path(json_out).resolve()
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(text, encoding="utf-8")
    elif emit:
        sys.stdout.write(text)
    return selection, record

def check(config_path, project_out):
    selection, _ = resolve(config_path, None, emit=False)
    materialize_project(config_path, project_out)
    print('SOCGEN_KCONFIG_CHECK_PASS mode={} selection={}'.format(selection['mode'], selection['name']))

def default_output(selection, record):
    key = configuration_key(record)
    return ROOT / "build" / "socgen" / "kconfig" / "{}_{}".format(selection["name"], key)

def configuration_key(record):
    # A changed template can move memory pools while the user's .config stays
    # unchanged. Keep its old allocation lock; allocate a separate new project.
    payload = record['dotconfig_sha256'] + record['project_yaml_sha256']
    return hashlib.sha256(payload.encode('ascii')).hexdigest()[:12]

def default_generated_project(selection, record):
    key = configuration_key(record)
    return (
        ROOT / "build" / "socgen" / "kconfig" / "projects" /
        "{}_{}".format(selection["name"], key) / "project.yaml"
    )

def write_kconfig_metadata(output, config_path, record):
    config_copy = output / "socgen.config"
    shutil.copyfile(str(config_path), str(config_copy))
    record = dict(record)
    record["archived_dotconfig"] = "socgen.config"
    record["archived_dotconfig_sha256"] = sha256(config_copy)
    project = output / "kconfig_project.json"
    project.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    manifest = output / "kconfig_manifest.sha256"
    manifest.write_text(
        "{}  socgen.config\n{}  kconfig_project.json\n".format(
            sha256(config_copy), sha256(project)
        ),
        encoding="ascii",
    )

def verify_output(output):
    output = Path(output).resolve()
    project_path = output / 'kconfig_project.json'
    archived_config = output / 'socgen.config'
    manifest = output / 'kconfig_manifest.sha256'
    for required in (project_path, archived_config, manifest, output / 'lock.yaml'):
        if not required.is_file():
            raise FrontendError('generated output is missing {}'.format(required))
    record = json.loads(project_path.read_text(encoding='utf-8'))
    if record.get('project_schema') != 2:
        raise FrontendError('unsupported Kconfig project schema')
    if record.get('frontend') != 'opensoc-kconfiglib-terminal':
        raise FrontendError('unexpected Kconfig frontend identity')
    if record.get('frontend_version') != FRONTEND_VERSION:
        raise FrontendError('Kconfig frontend version changed')
    if record.get('kconfiglib_version') != KCONFIGLIB_VERSION:
        raise FrontendError('Kconfiglib version changed')
    _, selection = load_selection(archived_config)
    if record.get('configuration_mode') != selection['mode']:
        raise FrontendError('archived Kconfig mode does not match project record')
    if record.get('archived_dotconfig_sha256') != sha256(archived_config):
        raise FrontendError('archived Kconfig checksum mismatch')
    if record.get('dotconfig_sha256') != sha256(archived_config):
        raise FrontendError('selected and archived Kconfig checksums differ')
    archived_project = output / 'project.yaml'
    if not archived_project.is_file():
        raise FrontendError('project output is missing archived project.yaml')
    expected_project = project_text(selection).encode('utf-8')
    expected_project_sha = hashlib.sha256(expected_project).hexdigest()
    if record.get('project_yaml_sha256') != expected_project_sha:
        raise FrontendError('archived Kconfig project selection changed')
    semantic = subprocess.run(['ruby', '-ryaml', '-e', 'expected=YAML.safe_load(STDIN.read, permitted_classes: [], aliases: false); actual=YAML.safe_load(File.read(ARGV.fetch(0)), permitted_classes: [], aliases: false); exit(actual == expected ? 0 : 1)', str(archived_project)], cwd=str(ROOT), input=expected_project.decode('utf-8'), text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if semantic.returncode != 0:
        raise FrontendError('archived project semantic mismatch')
    if record.get('project_name') != selection['name']:
        raise FrontendError('archived project name mismatch')
    expected_inputs = record.get('frontend_inputs', {})
    current_inputs = {relative(path): sha256(path) for path in FRONTEND_INPUTS}
    if expected_inputs != current_inputs:
        raise FrontendError('Kconfig frontend source closure changed')
    expected_manifest = [
        '{}  socgen.config'.format(sha256(archived_config)),
        '{}  kconfig_project.json'.format(sha256(project_path)),
    ]
    if manifest.read_text(encoding='ascii').splitlines() != expected_manifest:
        raise FrontendError('Kconfig manifest mismatch')
    run(['ruby', str(SOCGEN), 'verify', '--out', str(output)])
    print('SOCGEN_KCONFIG_VERIFY_PASS mode={} selection={} out={}'.format(selection['mode'], selection['name'], output))

def generate(config_path, output, project_out):
    selection, record = resolve(config_path, None, emit=False)
    output = Path(output).resolve() if output else default_output(selection, record)
    if output.exists() and any(output.iterdir()):
        verify_output(output)
        old_record = json.loads((output / 'kconfig_project.json').read_text(encoding='utf-8'))
        if old_record.get('dotconfig_sha256') != record['dotconfig_sha256']:
            raise FrontendError('existing output was generated from a different .config')
        print('SOCGEN_KCONFIG_GENERATE_PASS mode={} selection={} out={} reused=1'.format(selection['mode'], selection['name'], output))
        return
    output.mkdir(parents=True, exist_ok=True)
    generated_project = Path(project_out).resolve() if project_out else default_generated_project(selection, record)
    _, generated_project = materialize_project(config_path, generated_project)
    allocation_lock = generated_project.with_name('project.lock.yaml')
    run(['ruby', str(SOCGEN), 'lock', '--project', str(generated_project), '--lock', str(allocation_lock)])
    run(['ruby', str(SOCGEN), 'generate', '--project', str(generated_project), '--lock', str(allocation_lock), '--out', str(output)])
    write_kconfig_metadata(output, config_path, record)
    verify_output(output)
    print('SOCGEN_KCONFIG_GENERATE_PASS mode={} selection={} out={} reused=0'.format(selection['mode'], selection['name'], output))

def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', default=str(DEFAULT_CONFIG), help='Kconfig .config path (default: build/socgen/kconfig/.config)')
    subparsers = parser.add_subparsers(dest='command', required=True)
    subparsers.add_parser('menuconfig', help='open the terminal configuration menu')
    defconfig_parser = subparsers.add_parser('defconfig', help='load a versioned defconfig')
    defconfig_parser.add_argument('name', choices=DEFCONFIGS)
    subparsers.add_parser('olddefconfig', help='refresh defaults without interaction')
    resolve_parser = subparsers.add_parser('resolve', help='print the resolved project record')
    resolve_parser.add_argument('--json-out')
    resolve_parser.add_argument('--project-out')
    project_parser = subparsers.add_parser('project', help='write and validate project.yaml')
    project_parser.add_argument('--out', default=str(DEFAULT_PROJECT))
    check_parser = subparsers.add_parser('check', help='run the authoritative SocGen static check')
    check_parser.add_argument('--project-out', default=str(DEFAULT_PROJECT))
    generate_parser = subparsers.add_parser('generate', help='generate and verify the selected SoC')
    generate_parser.add_argument('--out')
    generate_parser.add_argument('--project-out')
    verify_parser = subparsers.add_parser('verify', help='verify a generated Kconfig output')
    verify_parser.add_argument('--out', required=True)
    return parser.parse_args()

def main():
    args = parse_args()
    if args.command == 'menuconfig':
        menuconfig(args.config)
    elif args.command == 'defconfig':
        write_defconfig(args.name, args.config)
    elif args.command == 'olddefconfig':
        olddefconfig(args.config)
    elif args.command == 'resolve':
        resolve(args.config, args.json_out, args.project_out)
    elif args.command == 'project':
        materialize_project(args.config, args.out)
    elif args.command == 'check':
        check(args.config, args.project_out)
    elif args.command == 'generate':
        generate(args.config, args.out, args.project_out)
    elif args.command == 'verify':
        verify_output(args.out)
if __name__ == '__main__':
    try:
        main()
    except (FrontendError, kconfiglib.KconfigError, subprocess.CalledProcessError, OSError, ValueError) as error:
        print('SOCGEN_KCONFIG_ERROR {}'.format(error), file=sys.stderr)
        sys.exit(2)
