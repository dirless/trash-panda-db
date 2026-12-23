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

  def test_version_constant_matches_shard_yml
    shard = repo_file("shard.yml")
    version = shard.match(/^version:\s*(\S+)/m).not_nil![1]
    assert_equal version, TrashPandaDB::VERSION
  end
end
