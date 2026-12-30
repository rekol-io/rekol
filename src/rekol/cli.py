"""Unified `rekol` command-line entrypoint.

Collapses the formerly separate console scripts into one Click group so the
tool presents a single `rekol <subcommand>` surface (REKOL — rekol.io).
"""

from __future__ import annotations

import click

from rekol.cli_archive import main as archive_cmd
from rekol.cli_bootstrap import main as bootstrap_cmd
from rekol.cli_capture import main as capture_cmd
from rekol.cli_confidence import confirm as confirm_cmd
from rekol.cli_confidence import flag_suspect as flag_suspect_cmd
from rekol.cli_coverage import main as coverage_cmd
from rekol.cli_docs_convert import main as import_cmd
from rekol.cli_doctor import main as doctor_cmd
from rekol.cli_hooks import hook_group
from rekol.cli_include import main as include_grp
from rekol.cli_index import main as index_grp
from rekol.cli_init import main as init_cmd
from rekol.cli_invalidate import main as invalidate_cmd
from rekol.cli_migrate import main as migrate_grp
from rekol.cli_propose import main as propose_cmd
from rekol.cli_read_first import main as read_first_cmd
from rekol.cli_resume import main as resume_grp
from rekol.cli_review import main as review_cmd
from rekol.cli_search import main as search_cmd
from rekol.cli_session_index import main as session_index_cmd
from rekol.cli_task import main as task_grp
from rekol.cli_update import main as update_cmd


@click.group()
@click.version_option(package_name="rekol")
def main() -> None:
    """REKOL — layered, cross-indexed memory with local vector search."""


# Leaf commands keep their own option/argument definitions; register under
# rebranded names. The two Click *groups* (index, migrate) nest, preserving
# their existing subverbs (e.g. `rekol index rebuild`).
main.add_command(search_cmd, name="search")
main.add_command(index_grp, name="index")
main.add_command(capture_cmd, name="capture")
main.add_command(invalidate_cmd, name="invalidate")
main.add_command(confirm_cmd, name="confirm")
main.add_command(flag_suspect_cmd, name="flag-suspect")
main.add_command(propose_cmd, name="propose")
main.add_command(bootstrap_cmd, name="bootstrap")
main.add_command(review_cmd, name="review")
main.add_command(migrate_grp, name="migrate")
main.add_command(session_index_cmd, name="session-index")
main.add_command(update_cmd, name="update")
main.add_command(archive_cmd, name="archive")
main.add_command(import_cmd, name="import")
main.add_command(init_cmd, name="init")
main.add_command(doctor_cmd, name="doctor")
main.add_command(read_first_cmd, name="read-first")
main.add_command(coverage_cmd, name="coverage")
main.add_command(include_grp, name="include")
main.add_command(task_grp, name="task")
main.add_command(resume_grp, name="resume")
main.add_command(hook_group, name="_hook")


# Enables `python -m rekol.cli` (used by the bin/rekol shim). The installed
# console-script entrypoint does not need this guard, but the `-m` invocation does.
if __name__ == "__main__":
    main()
