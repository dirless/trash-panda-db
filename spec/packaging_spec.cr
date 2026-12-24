require "./spec_helper"

class PackagingAndCiSpecTest < TPDBTest
  private def repo_file(path : String) : String
    File.read(File.expand_path("../#{path}", __DIR__))
  end

  def test_rpm_build_copies_license_and_readme_into_build_dir
    containerfile = repo_file("Containerfile.rpm")
    assert_includes containerfile, "COPY LICENSE README.md"
    assert_includes containerfile, "/root/rpmbuild/BUILD/"
  end

  def test_rpm_spec_sets_env_permissions_and_systemd_scriptlet_dependencies
    spec = repo_file("package/trash-panda-db.spec")
    assert_includes spec, "%attr(0640, root, trashpandadb) %config(noreplace)"
    assert_includes spec, "Requires(post): systemd"
    assert_includes spec, "Requires(preun): systemd"
    assert_includes spec, "Requires(postun): systemd"
  end

  def test_release_workflow_waits_for_podman_cluster_job
    workflow = repo_file(".github/workflows/rpm.yml")
    assert_includes workflow, "needs: [test, podman]"
  end

  def test_lint_workflow_verifies_ameba_checksum
    workflow = repo_file(".github/workflows/lint.yml")
    assert_includes workflow, "sha256sum -c -"
  end

  def test_just_install_matches_systemd_execstart_path
    justfile = repo_file("justfile")
    assert_includes justfile, "/usr/bin/trashpandadb"
    refute_includes justfile, "/usr/local/bin/trashpandadb"
  end

  def test_hammer_labels_podman_volumes_and_wires_the_client_token
    hammer = repo_file("src/hammer.cr")
    assert_includes hammer, ":/data:Z"
    assert_includes hammer, "TPDB_CLIENT_TOKEN"
    assert_includes hammer, "Could not fetch ID lists from any node"
  end

  def test_check_snapshot_closes_pager_and_lists_tables_dynamically
    snapshot = repo_file("src/check_snapshot.cr")
    assert_includes snapshot, "pager.close"
    refute_includes snapshot, "SELECT COUNT(*) FROM hammer"
  end

  # I-03 (#247): both workflows default to a read-only token; only the
  # release job in rpm.yml may write (contents: write for publishing).
  def test_workflows_default_to_readonly_permissions
    lint = repo_file(".github/workflows/lint.yml")
    assert_includes lint, "permissions:\n  contents: read"
    rpm = repo_file(".github/workflows/rpm.yml")
    assert_includes rpm, "permissions:\n  contents: read"
    assert_includes rpm, "permissions:\n      contents: write"
  end

  # I-09 (#253): exactly one `crystal: latest` leg (the ubuntu-latest early
  # warning); every other leg pins an exact version.
  def test_rpm_workflow_pins_crystal_versions_except_one_latest
    rpm = repo_file(".github/workflows/rpm.yml")
    assert_equal 1, rpm.scan(/crystal: latest/).size
    assert_includes rpm, "crystal: 1.22.3"
    assert_includes rpm, "crystal: 1.20.0"
  end

  # I-04 (#248): the scratch runtime stage runs as nobody, never root.
  def test_containerfile_runs_as_nobody
    containerfile = repo_file("Containerfile")
    assert_includes containerfile, "USER 65534"
  end

  # I-05 (#249): systemd sandbox additions, and no redundant ReadWritePaths
  # (StateDirectory + ProtectSystem=strict already grant the writable path).
  def test_systemd_unit_sandboxing
    unit = repo_file("package/trashpandadb.service")
    assert_includes unit, "SystemCallFilter=@system-service"
    assert_includes unit, "SystemCallArchitectures=native"
    assert_includes unit, "RestrictNamespaces=true"
    assert_includes unit, "ProtectProc=invisible"
    refute_includes unit, "ReadWritePaths="
    assert_includes unit, "StateDirectory=trashpandadb"
  end

  # I-06 (#250): %pre must not mask user/group creation failures behind an
  # unconditional `exit 0`.
  def test_rpm_pre_scriptlet_has_no_unconditional_exit_0
    spec = repo_file("package/trash-panda-db.spec")
    pre = spec[/^%pre\n(.*?)^%/m, 1]
    refute_includes pre, "exit 0"
  end

  # I-08 (#252): secret-shaped files are ignored, while the packaged env
  # template (which contains no real secrets) stays tracked.
  def test_gitignore_covers_secret_files
    gitignore = repo_file(".gitignore")
    assert_includes gitignore, "*.pem"
    assert_includes gitignore, "*.key"
    assert_includes gitignore, ".env"
    assert_includes gitignore, "!package/trashpandadb.env"
  end

  # I-07 (#251, web part): the landing page examples carry the client token
  # and point at the real install path (/usr/bin, matching justfile/RPM).
  def test_web_examples_require_token_and_use_usr_bin
    web = repo_file("web/index.html")
    assert_includes web, "TPDB_CLIENT_TOKEN"
    refute_includes web, "/usr/local/bin"
    assert_includes web, "copies to /usr/bin"
  end

  # S-04 (#242): hammer must not build shell command strings with the
  # interpolated --image value; invocations go through argv Process.run.
  def test_hammer_uses_argv_process_run_not_shell_strings
    hammer = repo_file("src/hammer.cr")
    refute_includes hammer, "system(\"podman"
    assert_includes hammer, "Process.run"
    assert_includes hammer, "IMAGE_RE"
  end

  # S-05 (#243): the hammer env file (replication key + client token) must
  # come from File.tempfile, never a predictable /tmp path.
  def test_hammer_env_file_is_a_tempfile_not_predictable_tmp
    hammer = repo_file("src/hammer.cr")
    assert_includes hammer, "File.tempfile"
    refute_includes hammer, "/tmp/tpdb-hammer-"
  end

  def test_version_constant_matches_shard_yml
    shard = repo_file("shard.yml")
    version = shard.match(/^version:\s*(\S+)/m).not_nil![1]
    assert_equal version, TrashPandaDB::VERSION
  end
end
