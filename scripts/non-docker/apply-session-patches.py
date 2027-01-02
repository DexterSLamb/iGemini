"""Apply the session library to a pinned CloudCLI tree after the common patches."""
import argparse
import pathlib
import subprocess


PATCHES = (
    "05-protection.patch",
    "10-source.patch",
    "20-store.patch",
    "30-rounds.patch",
    "40-import-ui.patch",
    "45-round-ui.patch",
    "50-workspace-ui.patch",
    "55-chat-composer.patch",
    "60-draft-recovery.patch",
    "65-shell-history-wheel.patch",
    "70-native-shell-escape.patch",
    "75-shell-background-wake.patch",
    "80-sidebar-removal.patch",
    "85-native-shell-input.patch",
    "90-early-escape-receipt.patch",
    "95-terminal-replay-io.patch",
    "96-session-mapping.patch",
    "97-restart-recovery.patch",
    "98-claude-input-pipe.patch",
    "99-shell-hook-pipe.patch",
    "100-chat-queue.patch",
    "105-native-transcript-order.patch",
    "110-terminal-viewport-lifecycle.patch",
    "115-queue-recovery.patch",
    "120-long-sessions.patch",
    "125-startup-recovery.patch",
    "130-brand-identity.patch",
    "135-stop-and-send.patch",
    "140-shell-markdown.patch",
    "145-shell-handoff.patch",
    "170-project-files.patch",
)


SHELL_PATCHES = (
    "shell-reader.patch",
    "shell-follow.patch",
    "150-shared-shell.patch",
    "155-shell-lifecycle.patch",
    "160-session-focus.patch",
    "165-shell-editor.patch",
    "175-shell-appearance.patch",
    "180-round-switch.patch",
    "185-round-status.patch",
    "190-shell-admission.patch",
    "195-app-text-size.patch",
    "200-shell-reader-reflow.patch",
    "205-shell-projection.patch",
    "210-terminal-resilience.patch",
    "215-markdown-ranges.patch",
)


def apply_shell(tree, patch_dir, service):
    command = ["git", "apply", "--binary", "--whitespace=nowarn"]
    if not service:
        command.append("--exclude=tests/session-round-ui/browser.test.mjs")
    series = b"".join((patch_dir / name).read_bytes() for name in SHELL_PATCHES)
    for options in (["--check"], []):
        subprocess.run(command + options + ["-"], input=series, cwd=tree, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_tree", type=pathlib.Path)
    parser.add_argument("--docker", type=pathlib.Path, metavar="NATIVE_PATCH")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--service", action="store_true")
    mode.add_argument("--service-shell", action="store_true")
    args = parser.parse_args()
    patch_dir = pathlib.Path(__file__).resolve().parent / "session-patches"
    if args.service_shell and args.docker:
        parser.error("The Docker variant is selected before the Shell layer")
    files = [] if args.service_shell else [patch_dir / name for name in PATCHES]
    for patch in files + [patch_dir / name for name in SHELL_PATCHES]:
        if not patch.is_file() or not patch.stat().st_size:
            parser.error(f"Missing session patch: {patch.name}")
    if args.service_shell:
        return apply_shell(args.source_tree, patch_dir, True)
    # Later layers can refine a file introduced or edited by an earlier one.
    # Feed Git one ordered stream so its dry run sees the same intermediate
    # file contents as the actual application. Neither pass changes the index.
    series = b"".join(patch.read_bytes() for patch in files)
    command = ["git", "apply", "--binary", "--whitespace=nowarn"]
    if args.docker:
        if not args.docker.is_file() or not args.docker.stat().st_size:
            parser.error("Missing Docker native session patch")
        series += args.docker.read_bytes()
        command.extend(["--exclude=src/components/session-copies/*", "--exclude=tests/session-copies-ui/*"])
        for module in ("source.ts", "store.js", "router.js", "files.js", "history.js",
                       "readable-history.js", "tests/source.test.ts", "tests/store.test.js"):
            command.append("--exclude=server/modules/session-copies/" + module)
    for options in (["--check"], []):
        subprocess.run(command + options + ["-"], input=series, cwd=args.source_tree, check=True)
    if args.docker:
        library = args.source_tree / "server/modules/session-copies"
        allowed = {"idle.ts", "ownership.ts", "index.js", "tests/protection.test.ts"}
        if {file.relative_to(library).as_posix() for file in library.rglob("*") if file.is_file()} != allowed:
            parser.error("Unexpected Docker session library contents")
        if "CopyStore" in (library / "index.js").read_text(encoding="utf-8"):
            parser.error("Docker must not initialize personal session storage")
    elif not args.service:
        apply_shell(args.source_tree, patch_dir, False)


if __name__ == "__main__":
    main()
