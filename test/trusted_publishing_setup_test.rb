# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "json"
require "tmpdir"
require_relative "../lib/trusted_publishing_setup"

module TrustedPublishingSetup
  # Fake `gh api`: records calls and answers from canned state.
  class FakeGh
    attr_reader :calls

    def initialize(default_branch: "main", environment: nil, policies: [], root_files: ["my_gem.gemspec"],
                   gemspec: "Gem::Specification.new do |spec|\n  spec.name = \"my_gem\"\nend\n", missing_repo: false)
      @default_branch = default_branch
      @environment = environment
      @policies = policies.map(&:dup)
      @root_files = root_files
      @gemspec = gemspec
      @missing_repo = missing_repo
      @calls = []
    end

    def writes
      @calls.reject { |c| c[:method] == "GET" }
    end

    def call(args, input)
      method = args[args.index("--method") + 1]
      path = args.find { |a| a.start_with?("repos/") }
      accept = args.include?("-H") ? args[args.index("-H") + 1] : nil
      @calls << { method: method, path: path, body: input && JSON.parse(input), accept: accept }
      return not_found if @missing_repo

      case [method, path.sub(/\?.*/, "")]
      in ["GET", %r{\Arepos/[^/]+/[^/]+\z}]
        ok("default_branch" => @default_branch)
      in ["GET", %r{/contents/\z}]
        ok(@root_files.map { |f| { "type" => "file", "name" => f } })
      in ["GET", %r{/contents/[^/]+\.gemspec\z}]
        [0, @gemspec, ""]
      in ["GET", %r{/environments/[^/]+\z}]
        @environment ? ok(@environment) : not_found
      in ["PUT", %r{/environments/[^/]+\z}]
        @environment ||= { "name" => "release" }
        ok(@environment)
      in ["GET", %r{/deployment-branch-policies\z}]
        @environment ? ok("total_count" => @policies.size, "branch_policies" => @policies) : not_found
      in ["POST", %r{/deployment-branch-policies\z}]
        body = JSON.parse(input)
        @policies << { "name" => body["name"], "type" => body["type"] }
        [0, JSON.generate(body), ""]
      else
        raise "unexpected gh call: #{args.inspect}"
      end
    end

    def ok(obj) = [0, JSON.generate(obj), ""]
    def not_found = [1, '{"message":"Not Found"}', "gh: Not Found (HTTP 404)"]
  end

  # Fake rubygems.org: a queue of responses per (method, path).
  class FakeRubyGems
    attr_reader :requests

    def initialize
      @routes = Hash.new { |h, k| h[k] = [] }
      @requests = []
    end

    def stub(method, path, code, body = "")
      @routes[[method, path]] << RubyGems::Response.new(code: code, body: body.is_a?(String) ? body : JSON.generate(body))
      self
    end

    def call(method, uri, headers, body)
      @requests << { method: method, path: uri.path, headers: headers.dup, body: body && JSON.parse(body) }
      queue = @routes[[method, uri.path]]
      raise "unexpected rubygems request #{method} #{uri.path}" if queue.empty?

      queue.size > 1 ? queue.shift : queue.first
    end

    def posts
      @requests.select { |r| r[:method] == "POST" }
    end
  end

  class FakeTTY < StringIO
    def tty? = true

    def noecho
      yield self
    end
  end

  class SetupTest < Minitest::Test
    TP_PATH = "/api/v1/gems/my_gem/trusted_publishers"
    PENDING_PATH = "/api/v1/oidc/pending_trusted_publishers"

    def run_cli(argv, gh: FakeGh.new, rg: FakeRubyGems.new, env: { "RUBYGEMS_API_KEY" => "k", "RUBYGEMS_OTP" => "123456" },
                stdin: StringIO.new)
      out = StringIO.new
      err = StringIO.new
      github = GitHub.new(dry_run: argv.include?("--dry-run"), out: out, runner: gh)
      rubygems = RubyGems.new(out: out, env: env, stdin: stdin, stderr: err, transport: rg)
      code = CLI.new(argv, stdin: stdin, stdout: out, stderr: err, env: env, github: github, rubygems: rubygems).run
      [code, out.string, err.string]
    end

    # ------------------------------------------------ CLI parsing

    def test_help
      code, out, = run_cli(["--help"])
      assert_equal 0, code
      assert_includes out, "Usage: setup-trusted-publishing"
      assert_includes out, "--pending"
    end

    def test_no_repos_is_usage_error
      code, _, err = run_cli([])
      assert_equal 2, code
      assert_includes err, "no repositories given"
    end

    def test_unknown_option_is_usage_error
      code, _, err = run_cli(["--nope", "my_gem"])
      assert_equal 2, code
      assert_includes err, "invalid option"
    end

    def test_skip_both_is_usage_error
      code, _, err = run_cli(["--skip-github", "--skip-rubygems", "my_gem"])
      assert_equal 2, code
    end

    def test_gem_override_rejected_for_bulk
      code, _, err = run_cli(["--gem", "x", "a", "b"])
      assert_equal 2, code
      assert_includes err, "--gem applies to a single repository"
    end

    def test_bare_repo_name_uses_default_owner_and_repo_gem
      gh = FakeGh.new(default_branch: "master")
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 201, {})
      code, out, = run_cli(["my_gem", "--skip-rubygems"], gh: gh)
      assert_equal 0, code, out
      assert(gh.calls.all? { |c| c[:path].start_with?("repos/Invoca/my_gem") })
      assert_empty rg.requests
    end

    def test_owner_option
      gh = FakeGh.new
      code, = run_cli(["--owner", "other-org", "my_gem", "--skip-rubygems"], gh: gh)
      assert_equal 0, code
      assert(gh.calls.all? { |c| c[:path].start_with?("repos/other-org/my_gem") })
    end

    # ------------------------------------------------ file parsing

    def write_list(content)
      dir = Dir.mktmpdir
      path = File.join(dir, "gems.txt")
      File.write(path, content)
      path
    end

    def test_file_parsing
      path = write_list(<<~LIST)
        # comment
        Invoca/my_gem

        other-org/tools ruby_tools        # gem name differs
        Invoca/multi_track multi_track master,v0.x-master
        Invoca/branch_only ,release
        Invoca/single_branch some_gem stable
      LIST
      gh = FakeGh.new
      gh = FakeGh.new(root_files: ["README.md"])
      rg = FakeRubyGems.new
      %w[my_gem ruby_tools multi_track branch_only some_gem].each do |g|
        rg.stub("POST", "/api/v1/gems/#{g}/trusted_publishers", 201, {})
      end
      code, out, err = run_cli(["--file", path], gh: gh, rg: rg)
      assert_equal 0, code, out + err
      repos = rg.posts.map { |r| r[:body].dig("trusted_publisher", "repository_name") }
      assert_equal %w[my_gem tools multi_track branch_only single_branch], repos
      gem_repo = rg.posts[1][:body]["trusted_publisher"]
      assert_equal "other-org", gem_repo["repository_owner"]
      policies = gh.calls.select { |c| c[:method] == "POST" }.map { |c| [c[:path].split("/")[2], c[:body]["name"]] }
      assert_includes policies, %w[multi_track master]
      assert_includes policies, %w[multi_track v0.x-master]
      assert_includes policies, %w[branch_only release]
      assert_includes policies, %w[single_branch stable]
      assert_includes out, "Summary: 5 succeeded, 0 failed"
    end

    def test_file_too_many_fields
      path = write_list("Invoca/a b c d\n")
      code, _, err = run_cli(["--file", path])
      assert_equal 2, code
      assert_includes err, "too many fields"
    end

    def test_missing_file
      code, _, err = run_cli(["--file", "/nonexistent/list.txt"])
      assert_equal 2, code
      assert_includes err, "cannot read --file"
    end

    # ------------------------------------------------ gem detection

    def test_detects_gem_name_from_root_gemspec
      gh = FakeGh.new(root_files: ["README.md", "renamed.gemspec"],
                      gemspec: "# spec.name = 'commented'\nGem::Specification.new do |s|\n  s.name = 'actual_name'\nend\n")
      rg = FakeRubyGems.new.stub("POST", "/api/v1/gems/actual_name/trusted_publishers", 201, {})
      code, out, = run_cli(["Invoca/repo_name"], gh: gh, rg: rg)
      assert_equal 0, code, out
      assert_equal 1, rg.posts.size
      assert_includes out, "actual_name (from the root gemspec)"
    end

    def test_falls_back_to_repo_name_without_gemspec
      gh = FakeGh.new(root_files: ["README.md"])
      rg = FakeRubyGems.new.stub("POST", "/api/v1/gems/my_gem/trusted_publishers", 201, {})
      code, out, = run_cli(["Invoca/my_gem"], gh: gh, rg: rg)
      assert_equal 0, code, out
      assert_includes out, "repo name; no root gemspec found"
    end

    def test_ambiguous_gemspecs_fail_that_repo
      gh = FakeGh.new(root_files: ["a.gemspec", "b.gemspec"])
      rg = FakeRubyGems.new
      code, out, = run_cli(["Invoca/my_gem"], gh: gh, rg: rg)
      assert_equal 1, code
      assert_includes out, "2 root gemspecs"
      assert_empty rg.requests
      assert_empty gh.writes
    end

    def test_gem_override
      gh = FakeGh.new(root_files: ["a.gemspec", "b.gemspec"])
      rg = FakeRubyGems.new.stub("POST", "/api/v1/gems/chosen/trusted_publishers", 201, {})
      code, out, = run_cli(["Invoca/my_gem", "--gem", "chosen"], gh: gh, rg: rg)
      assert_equal 0, code, out
      refute(gh.calls.any? { |c| c[:path].include?("/contents/") })
    end

    # ------------------------------------------------ dry run

    def test_dry_run_prints_and_writes_nothing
      gh = FakeGh.new(default_branch: "master")
      rg = FakeRubyGems.new
      stdin = FakeTTY.new
      code, out, err = run_cli(["Invoca/my_gem", "--dry-run"], gh: gh, rg: rg, env: {}, stdin: stdin)
      assert_equal 0, code, out + err
      assert_empty gh.writes
      assert_empty rg.requests
      assert_equal 0, stdin.pos, "dry run must not read secrets from stdin"
      assert_includes out, "[dry-run] GitHub: created environment release"
      assert_includes out, "[dry-run] GitHub: would add branch policy master"
      assert_includes out, "[dry-run] RubyGems: would POST https://rubygems.org/api/v1/gems/my_gem/trusted_publishers"
      assert_includes out, '"workflow_filename":"gem-release.yml"'
      assert_includes out, '"workflow_repository_owner":"Invoca"'
      assert_includes out, '"workflow_repository_name":"gem-release-workflows"'
      assert_includes out, '"environment":"release"'
    end

    def test_dry_run_pending
      code, out, = run_cli(["Invoca/my_gem", "--dry-run", "--pending", "--skip-github"])
      assert_equal 0, code, out
      assert_includes out, "[dry-run] RubyGems: would POST https://rubygems.org/api/v1/oidc/pending_trusted_publishers"
      assert_includes out, '"rubygem_name":"my_gem"'
    end

    # ------------------------------------------------ GitHub

    def test_creates_environment_and_default_branch_policy
      gh = FakeGh.new(default_branch: "master")
      code, out, = run_cli(["Invoca/my_gem", "--skip-rubygems"], gh: gh)
      assert_equal 0, code, out
      put = gh.calls.find { |c| c[:method] == "PUT" }
      assert_equal "repos/Invoca/my_gem/environments/release", put[:path]
      assert_equal({ "deployment_branch_policy" => { "protected_branches" => false, "custom_branch_policies" => true } },
                   put[:body])
      posts = gh.calls.select { |c| c[:method] == "POST" }
      assert_equal [{ "name" => "master", "type" => "branch" }], posts.map { |c| c[:body] }
      assert_includes out, "created environment release"
    end

    def test_multi_branch_and_idempotent_rerun
      gh = FakeGh.new(environment: { "name" => "release" }, policies: [{ "name" => "master", "type" => "branch" }])
      code, out, = run_cli(["Invoca/my_gem", "--branches", "master,v0.x-master", "--skip-rubygems"], gh: gh)
      assert_equal 0, code, out
      posts = gh.calls.select { |c| c[:method] == "POST" }
      assert_equal ["v0.x-master"], posts.map { |c| c[:body]["name"] }
      assert_includes out, "branch policy master already present"
      assert_includes out, "added branch policy v0.x-master"

      gh.calls.clear
      code, out, = run_cli(["Invoca/my_gem", "--branches", "master,v0.x-master", "--skip-rubygems"], gh: gh)
      assert_equal 0, code, out
      assert_empty(gh.calls.select { |c| c[:method] == "POST" })
    end

    def test_notes_extra_policies_without_removing
      gh = FakeGh.new(environment: { "name" => "release" },
                      policies: [{ "name" => "main", "type" => "branch" }, { "name" => "old", "type" => "branch" }])
      code, out, = run_cli(["Invoca/my_gem", "--branches", "main", "--skip-rubygems"], gh: gh)
      assert_equal 0, code
      assert_includes out, "also allows old (left unchanged)"
      refute(gh.calls.any? { |c| c[:method] == "DELETE" })
    end

    def test_custom_environment_name
      gh = FakeGh.new
      code, = run_cli(["Invoca/my_gem", "--environment", "publish", "--skip-rubygems"], gh: gh)
      assert_equal 0, code
      assert(gh.writes.all? { |c| c[:path].include?("/environments/publish") })
    end

    def test_github_failure_is_reported
      gh = FakeGh.new(missing_repo: true)
      code, out, = run_cli(["Invoca/nope", "--skip-rubygems"], gh: gh)
      assert_equal 1, code
      assert_includes out, "ERROR: GitHub: cannot read Invoca/nope"
    end

    # ------------------------------------------------ RubyGems

    def test_rubygems_create_sends_expected_request
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 201, { "id" => 1 })
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg)
      assert_equal 0, code, out
      req = rg.posts.first
      assert_equal "k", req[:headers]["Authorization"]
      assert_equal "123456", req[:headers]["OTP"]
      assert_equal "application/json", req[:headers]["Content-Type"]
      assert_equal({
                     "trusted_publisher_type" => "OIDC::TrustedPublisher::GitHubAction",
                     "trusted_publisher" => {
                       "repository_owner" => "Invoca",
                       "repository_name" => "my_gem",
                       "workflow_filename" => "gem-release.yml",
                       "workflow_repository_owner" => "Invoca",
                       "workflow_repository_name" => "gem-release-workflows",
                       "environment" => "release"
                     }
                   }, req[:body])
      assert_includes out, "registered trusted publisher for my_gem"
      refute_includes out, "k123456"
    end

    def test_already_configured_422_is_noop
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 422,
                                 { "errors" => { "rubygem" => ["has already been configured with this trusted publisher"] } })
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg)
      assert_equal 0, code, out
      assert_includes out, "already configured"
    end

    def test_422_checked_against_listing
      rg = FakeRubyGems.new
                      .stub("POST", TP_PATH, 422, { "errors" => { "base" => ["duplicate"] } })
                      .stub("GET", TP_PATH, 200, [{ "id" => 3, "trusted_publisher" => {
                              "repository_owner" => "Invoca", "repository_name" => "my_gem",
                              "workflow_filename" => "gem-release.yml", "environment" => "release",
                              "workflow_repository_owner" => "Invoca", "workflow_repository_name" => "gem-release-workflows"
                            } }])
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg)
      assert_equal 0, code, out
      assert_includes out, "already configured"
    end

    def test_other_422_fails
      rg = FakeRubyGems.new
                      .stub("POST", TP_PATH, 422, { "errors" => { "workflow_filename" => ["is invalid"] } })
                      .stub("GET", TP_PATH, 200, [])
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg)
      assert_equal 1, code
      assert_includes out, "HTTP 422"
    end

    def test_otp_401_reprompts_and_retries
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 401, "Your OTP code is incorrect. Please check it and retry.")
      # second call succeeds: queue returns 401 first then 201
      rg.stub("POST", TP_PATH, 201, {})
      stdin = FakeTTY.new("654321\n")
      code, out, err = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg, stdin: stdin,
                               env: { "RUBYGEMS_API_KEY" => "k", "RUBYGEMS_OTP" => "000000" })
      assert_equal 0, code, out + err
      assert_equal %w[000000 654321], rg.posts.map { |r| r[:headers]["OTP"] }
      assert_includes err, "fresh 6-digit"
    end

    def test_otp_401_without_tty_fails
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 401, "You have enabled multifactor authentication but no OTP code provided.")
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg, env: { "RUBYGEMS_API_KEY" => "k" })
      assert_equal 1, code
      assert_includes out, "OTP required"
    end

    def test_bulk_reuses_fresh_otp
      rg = FakeRubyGems.new
      rg.stub("POST", "/api/v1/gems/a/trusted_publishers", 401, "Your OTP code is incorrect.")
      rg.stub("POST", "/api/v1/gems/a/trusted_publishers", 201, {})
      rg.stub("POST", "/api/v1/gems/b/trusted_publishers", 201, {})
      stdin = FakeTTY.new("654321\n")
      code, out, err = run_cli(["Invoca/a", "Invoca/b", "--skip-github"],
                               gh: FakeGh.new(root_files: ["README.md"]), rg: rg, stdin: stdin, env: { "RUBYGEMS_API_KEY" => "secret-key", "RUBYGEMS_OTP" => "000000" })
      assert_equal 0, code, out + err
      assert_equal "654321", rg.posts.last[:headers]["OTP"]
      refute_includes out + err, "secret-key"
    end

    def test_prompts_for_api_key_when_unset
      rg = FakeRubyGems.new.stub("POST", TP_PATH, 201, {})
      stdin = FakeTTY.new("typed-key\n")
      code, out, err = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg, stdin: stdin, env: { "RUBYGEMS_OTP" => "1" })
      assert_equal 0, code, out + err
      assert_equal "typed-key", rg.posts.first[:headers]["Authorization"]
      refute_includes out + err, "typed-key"
    end

    def test_404_falls_back_to_pending
      rg = FakeRubyGems.new
                      .stub("POST", TP_PATH, 404, "This rubygem could not be found.")
                      .stub("POST", PENDING_PATH, 201, {})
      code, out, = run_cli(["Invoca/my_gem", "--skip-github"], rg: rg)
      assert_equal 0, code, out
      pending = rg.posts.last
      assert_equal PENDING_PATH, pending[:path]
      assert_equal "my_gem", pending[:body]["rubygem_name"]
      assert_equal "gem-release.yml", pending[:body].dig("trusted_publisher", "workflow_filename")
      assert_includes out, "expires 12 hours"
    end

    def test_pending_flag_skips_gem_endpoint
      rg = FakeRubyGems.new.stub("POST", PENDING_PATH, 201, {})
      code, out, = run_cli(["Invoca/my_gem", "--skip-github", "--pending"], rg: rg)
      assert_equal 0, code, out
      assert_equal [PENDING_PATH], rg.posts.map { |r| r[:path] }
      assert_includes out, "PENDING trusted publisher"
      assert_includes out, "expires 12 hours"
    end

    def test_pending_endpoint_unavailable
      rg = FakeRubyGems.new.stub("POST", PENDING_PATH, 404, "<!DOCTYPE html><title>Page not found | RubyGems.org")
      code, out, = run_cli(["Invoca/my_gem", "--skip-github", "--pending"], rg: rg)
      assert_equal 1, code
      assert_includes out, "pending trusted publisher API"
      assert_includes out, "not available"
    end

    def test_bulk_continues_after_failure
      gh = FakeGh.new(root_files: ["README.md"])
      rg = FakeRubyGems.new
                      .stub("POST", "/api/v1/gems/a/trusted_publishers", 403, "Forbidden")
                      .stub("POST", "/api/v1/gems/b/trusted_publishers", 201, {})
      code, out, = run_cli(["Invoca/a", "Invoca/b", "--skip-github"], gh: gh, rg: rg)
      assert_equal 1, code
      assert_equal 2, rg.posts.size
      assert_includes out, "Summary: 1 succeeded, 1 failed"
      assert_includes out, "FAILED Invoca/a"
    end
  end
end
