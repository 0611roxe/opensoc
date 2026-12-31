import os

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.platform_profile_loader as platform_profile_loader
import socgen.lib.project.project_schema_validator as project_schema_validator
from socgen.lib.support import dig, has_value, realpath, stringify


def build(*, root, name, profile, provider, options=None, platform=None):
    if options is None:
        options = {}
    if platform is None:
        platform = platform_profile_loader.single_profile(root)
    try:
        root = realpath(root)
        policy = platform_profile_loader.load(os.path.join(root, "soc/platform_profiles"), platform)
        recipe = policy.get("project_template")
        if not has_value(recipe):
            fail_template(f"platform {stringify(platform)} has no initialization recipe")
        path = realpath(os.path.join(root, recipe["emitter"]))
        if not path.startswith(f"{root}/"):
            fail_template("platform recipe escapes repository")
        import importlib.util

        spec = importlib.util.spec_from_file_location(recipe["module"], path)
        if not spec or not spec.loader:
            fail_template("invalid platform template")
        builder = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(builder)
        project = builder.build(
            root=root, name=name, profile=profile, provider=provider, options=options
        )
        project_schema_validator.validate(project)
        if not (
            project.get("name") == name
            and project.get("platform_profile") == platform
            and (dig(project, "cpu", "provider") == provider)
        ):
            fail_template("platform recipe changed the requested identity")
        return project
    except (OSError, NameError) as error:
        return fail_template(f"platform recipe cannot be loaded: {error}")


def fail_template(message):
    raise diagnostics.Error(message, code="SOCGEN-E423", context="project initialization")
