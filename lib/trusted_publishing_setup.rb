# frozen_string_literal: true

# Sets up trusted publishing for gems that release through the reusable
# workflow in this repository:
#
#   1. GitHub: create the `release` environment in the gem's repository and
#      allow the release branch(es) to deploy to it.
#   2. rubygems.org: register a GitHub Actions trusted publisher for the gem.
#
# Both steps are idempotent. Uses only the Ruby standard library and the `gh`
# CLI (for GitHub API calls, so it reuses your existing `gh auth` login).

require "json"
require "net/http"
require "open3"
require "optparse"
require "shellwords"
require "uri"

begin
  require "io/console"
rescue LoadError
  # Hidden prompts fall back to plain input.
end

module TrustedPublishingSetup
  VERSION = "1.0.0"

  DEFAULT_OWNER = "Invoca"
  DEFAULT_WORKFLOW_REPO = "Invoca/gem-release-workflows"
  DEFAULT_WORKFLOW_FILENAME = "gem-release.yml"
  DEFAULT_ENVIRONMENT = "release"
  RUBYGEMS_HOST = "https://rubygems.org"
  PUBLISHER_TYPE = "OIDC::TrustedPublisher::GitHubAction"

  class Error < StandardError; end
  class UsageError < Error; end

  # One repository/gem to configure.
  Target = Struct.new(:owner, :repo, :gem, :branches, keyword_init: true) do
    def full_name = "#{owner}/#{repo}"
  end

  # Result of configuring one target.
  Result = Struct.new(:target, :ok, :messages, keyword_init: true)

  # ---------------------------------------------------------------- CLI

  class CLI
    def initialize(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV,
                   github: nil, rubygems: nil)
      @argv = argv.dup
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @env = env
      @github = github
      @rubygems = rubygems
    end

    def run
      options = parse_options
      return 0 if options[:exit]

      targets = build_targets(options)
      raise UsageError, "no repositories given (pass owner/repo arguments or --file PATH)" if targets.empty?

      github = @github || GitHub.new(dry_run: options[:dry_run], out: @stdout)
      rubygems = @rubygems || RubyGems.new(
        dry_run: options[:dry_run], out: @stdout, env: @env, stdin: @stdin, stderr: @stderr
      )

      results = targets.map do |target|
        Runner.new(target, options, github: github, rubygems: rubygems, out: @stdout).run
      end

      failed = results.reject(&:ok)
      if results.size > 1
        @stdout.puts
        @stdout.puts "Summary: #{results.size - failed.size} succeeded, #{failed.size} failed"
        failed.each { |r| @stdout.puts "  FAILED #{r.target.full_name}" }
      end
      failed.empty? ? 0 : 1
    rescue UsageError => e
      @stderr.puts "error: #{e.message}"
      @stderr.puts "Run with --help for usage."
      2
    rescue Error => e
      @stderr.puts "error: #{e.message}"
      1
    rescue Interrupt
      @stderr.puts "\ninterrupted"
      130
    end

    private

    def parse_options
      options = {
        owner: DEFAULT_OWNER,
        workflow_repo: DEFAULT_WORKFLOW_REPO,
        workflow_filename: DEFAULT_WORKFLOW_FILENAME,
        environment: DEFAULT_ENVIRONMENT,
        dry_run: false,
        pending: false,
        skip_github: false,
        skip_rubygems: false,
        file: nil,
        gem: nil,
        branches: nil
      }
      parser = OptionParser.new do |o|
        o.banner = <<~USAGE
          Usage: setup-trusted-publishing [options] [REPO...]

          REPO is owner/repo, or a bare repo name (owner defaults to #{DEFAULT_OWNER}).
          Creates the GitHub `release` environment with its branch policy and registers
          the rubygems.org trusted publisher. Safe to re-run.
        USAGE
        o.on("--owner OWNER", "Owner for bare repo names (default: #{DEFAULT_OWNER})") { |v| options[:owner] = v }
        o.on("--gem NAME", "Gem name, when it differs from the repo name (single repo only)") { |v| options[:gem] = v }
        o.on("--branches LIST", "Comma-separated release branches (default: the repo's default branch)") do |v|
          options[:branches] = split_branches(v)
        end
        o.on("--file PATH", "Bulk list: one `owner/repo [gem_name] [branch1,branch2]` per line") { |v| options[:file] = v }
        o.on("--dry-run", "Print the actions without writing anything or asking for secrets") { options[:dry_run] = true }
        o.on("--pending", "Register a pending trusted publisher (gem not yet on rubygems.org)") { options[:pending] = true }
        o.on("--skip-github", "Do not touch the GitHub environment") { options[:skip_github] = true }
        o.on("--skip-rubygems", "Do not touch rubygems.org") { options[:skip_rubygems] = true }
        o.on("--workflow-repo OWNER/REPO", "Reusable workflow repository (default: #{DEFAULT_WORKFLOW_REPO})") do |v|
          options[:workflow_repo] = v
        end
        o.on("--workflow-filename NAME", "Reusable workflow file (default: #{DEFAULT_WORKFLOW_FILENAME})") do |v|
          options[:workflow_filename] = v
        end
        o.on("--environment NAME", "GitHub environment (default: #{DEFAULT_ENVIRONMENT})") { |v| options[:environment] = v }
        o.on("-h", "--help", "Show this help") do
          @stdout.puts o
          options[:exit] = true
        end
        o.on("--version", "Show the version") do
          @stdout.puts VERSION
          options[:exit] = true
        end
      end
      begin
        options[:repos] = parser.parse(@argv)
      rescue OptionParser::ParseError => e
        raise UsageError, e.message
      end
      unless options[:workflow_repo].count("/") == 1
        raise UsageError, "--workflow-repo must be OWNER/REPO"
      end
      if options[:skip_github] && options[:skip_rubygems]
        raise UsageError, "--skip-github and --skip-rubygems together leave nothing to do"
      end
      options
    end

    def split_branches(value)
      value.to_s.split(",").map(&:strip).reject(&:empty?)
    end

    def build_targets(options)
      return [] if options[:exit]

      entries = options[:repos].map { |r| { repo: r, gem: nil, branches: nil } }
      entries.concat(parse_file(options[:file])) if options[:file]

      if options[:gem] && entries.size > 1
        raise UsageError, "--gem applies to a single repository; put gem names in the --file list instead"
      end
      if options[:branches]&.empty?
        raise UsageError, "--branches needs at least one branch"
      end

      entries.map do |entry|
        owner, repo = split_repo(entry[:repo], options[:owner])
        Target.new(
          owner: owner,
          repo: repo,
          gem: entry[:gem] || options[:gem],
          branches: entry[:branches] || options[:branches]
        )
      end
    end

    def split_repo(value, default_owner)
      parts = value.to_s.strip.split("/")
      case parts.size
      when 1 then [default_owner, parts[0]]
      when 2 then parts
      else raise UsageError, "invalid repository #{value.inspect} (expected owner/repo)"
      end.tap do |owner, repo|
        raise UsageError, "invalid repository #{value.inspect}" if owner.empty? || repo.empty?
      end
    end

    # Lines: owner/repo [gem_name] [branch1,branch2]. Blank lines and # comments are ignored.
    def parse_file(path)
      content = path == "-" ? @stdin.read : File.read(path)
      entries = []
      content.each_line.with_index(1) do |raw, lineno|
        line = raw.sub(/#.*/, "").strip
        next if line.empty?

        fields = line.split(/\s+/)
        raise UsageError, "#{path}:#{lineno}: too many fields: #{line.inspect}" if fields.size > 3

        entry = { repo: fields[0], gem: nil, branches: nil }
        fields[1..].each do |field|
          if field.include?(",")
            raise UsageError, "#{path}:#{lineno}: branches listed twice" if entry[:branches]
            entry[:branches] = split_branches(field)
          elsif entry[:gem].nil? && entry[:branches].nil?
            entry[:gem] = field
          elsif entry[:branches].nil? && fields.size == 3 && field == fields[2]
            # Third field without a comma: a single branch.
            entry[:branches] = [field]
          else
            raise UsageError, "#{path}:#{lineno}: cannot parse #{field.inspect}"
          end
        end
        entries << entry
      end
      entries
    rescue Errno::ENOENT, Errno::EACCES => e
      raise UsageError, "cannot read --file #{path}: #{e.message}"
    end
  end

  # ------------------------------------------------------------ Runner

  class Runner
    def initialize(target, options, github:, rubygems:, out:)
      @target = target
      @options = options
      @github = github
      @rubygems = rubygems
      @out = out
    end

    def run
      messages = []
      @out.puts "== #{@target.full_name}#{' (dry run)' if @options[:dry_run]}"
      resolve_gem_name unless @options[:skip_rubygems]
      setup_github unless @options[:skip_github]
      setup_rubygems unless @options[:skip_rubygems]
      Result.new(target: @target, ok: true, messages: messages)
    rescue Error => e
      @out.puts "   ERROR: #{e.message}"
      Result.new(target: @target, ok: false, messages: [e.message])
    end

    private

    def resolve_gem_name
      return if @target.gem

      detected = @github.detect_gem_name(@target)
      if detected
        @target.gem = detected
        @out.puts "   gem name: #{detected} (from the root gemspec)"
      else
        @target.gem = @target.repo
        @out.puts "   gem name: #{@target.repo} (repo name; no root gemspec found)"
      end
    end

    def resolve_branches
      return @target.branches if @target.branches && !@target.branches.empty?

      branch = @github.default_branch(@target)
      @target.branches = [branch]
      @out.puts "   release branches: #{branch} (default branch)"
      @target.branches
    end

    def setup_github
      branches = resolve_branches
      env = @options[:environment]
      prefix = @options[:dry_run] ? "[dry-run] " : ""

      existing = @github.environment(@target, env)
      @github.put_environment(@target, env)
      @out.puts "   #{prefix}GitHub: #{existing ? 'updated' : 'created'} environment #{env} " \
                "(deployment branches: selected branches)"

      policies = existing ? @github.branch_policies(@target, env) : []
      present = policies.select { |p| (p["type"] || "branch") == "branch" }.map { |p| p["name"] }
      branches.each do |branch|
        if present.include?(branch)
          @out.puts "   #{prefix}GitHub: branch policy #{branch} already present"
        else
          @github.add_branch_policy(@target, env, branch)
          @out.puts "   #{prefix}GitHub: #{@options[:dry_run] ? 'would add' : 'added'} branch policy #{branch}"
        end
      end
      extra = present - branches
      unless extra.empty?
        @out.puts "   GitHub: note: environment #{env} also allows #{extra.join(', ')} (left unchanged)"
      end
      tags = policies.select { |p| p["type"] == "tag" }.map { |p| p["name"] }
      unless tags.empty?
        @out.puts "   GitHub: note: environment #{env} also allows tags #{tags.join(', ')} (left unchanged)"
      end
    end

    def setup_rubygems
      wf_owner, wf_repo = @options[:workflow_repo].split("/", 2)
      publisher = {
        "repository_owner" => @target.owner,
        "repository_name" => @target.repo,
        "workflow_filename" => @options[:workflow_filename],
        "workflow_repository_owner" => wf_owner,
        "workflow_repository_name" => wf_repo,
        "environment" => @options[:environment]
      }
      body = { "trusted_publisher_type" => PUBLISHER_TYPE, "trusted_publisher" => publisher }
      prefix = @options[:dry_run] ? "[dry-run] " : ""

      if @options[:dry_run]
        path = @options[:pending] ? "/api/v1/oidc/pending_trusted_publishers" : "/api/v1/gems/#{@target.gem}/trusted_publishers"
        dry_body = @options[:pending] ? { "rubygem_name" => @target.gem }.merge(body) : body
        @out.puts "   [dry-run] RubyGems: would POST #{RUBYGEMS_HOST}#{path}"
        @out.puts "   [dry-run]   #{JSON.generate(dry_body)}"
        unless @options[:pending]
          @out.puts "   [dry-run]   (if the gem does not exist yet, would POST " \
                    "#{RUBYGEMS_HOST}/api/v1/oidc/pending_trusted_publishers instead)"
        end
        return
      end

      outcome = if @options[:pending]
                  @rubygems.create_pending(@target.gem, body)
                else
                  @rubygems.create(@target.gem, body)
                end

      case outcome
      when :created
        @out.puts "   #{prefix}RubyGems: registered trusted publisher for #{@target.gem}"
      when :exists
        @out.puts "   RubyGems: trusted publisher for #{@target.gem} already configured"
      when :pending_created
        @out.puts "   RubyGems: registered PENDING trusted publisher for #{@target.gem}"
        pending_note
      when :pending_exists
        @out.puts "   RubyGems: pending trusted publisher for #{@target.gem} already configured"
        pending_note
      when :gem_missing
        @out.puts "   RubyGems: #{@target.gem} is not on rubygems.org yet; registering a pending trusted publisher"
        case @rubygems.create_pending(@target.gem, body)
        when :pending_created
          @out.puts "   RubyGems: registered PENDING trusted publisher for #{@target.gem}"
        when :pending_exists
          @out.puts "   RubyGems: pending trusted publisher for #{@target.gem} already configured"
        end
        pending_note
      end
    end

    def pending_note
      @out.puts "   RubyGems: note: a pending trusted publisher expires 12 hours after it is created " \
                "unless the gem is pushed before then"
    end
  end

  # ------------------------------------------------------------ GitHub

  class GitHub
    def initialize(dry_run: false, out: $stdout, runner: nil)
      @dry_run = dry_run
      @out = out
      @runner = runner || method(:run_gh)
    end

    # Returns the environment object, or nil if it does not exist.
    def environment(target, env)
      status, body, err = api("GET", "repos/#{target.full_name}/environments/#{env}")
      return JSON.parse(body) if status.zero?
      return nil if not_found?(err, body)

      raise Error, "GitHub: cannot read environment #{env} of #{target.full_name}: #{clean(err)}"
    end

    def put_environment(target, env)
      payload = { "deployment_branch_policy" => { "protected_branches" => false, "custom_branch_policies" => true } }
      path = "repos/#{target.full_name}/environments/#{env}"
      return if @dry_run

      status, body, err = api("PUT", path, payload)
      return if status.zero?

      raise Error, "GitHub: cannot create environment #{env} in #{target.full_name} " \
                   "(admin access is required): #{clean(err)} #{clean(body)}".strip
    end

    def branch_policies(target, env)
      policies = []
      page = 1
      loop do
        status, body, err = api(
          "GET", "repos/#{target.full_name}/environments/#{env}/deployment-branch-policies?per_page=100&page=#{page}"
        )
        if status != 0
          return policies if not_found?(err, body) # environment has no custom policies yet
          raise Error, "GitHub: cannot list branch policies of #{target.full_name}: #{clean(err)}"
        end
        batch = JSON.parse(body)["branch_policies"] || []
        policies.concat(batch)
        break if batch.size < 100

        page += 1
      end
      policies
    end

    def add_branch_policy(target, env, branch)
      return if @dry_run

      status, body, err = api(
        "POST", "repos/#{target.full_name}/environments/#{env}/deployment-branch-policies",
        { "name" => branch, "type" => "branch" }
      )
      return if status.zero?
      return if (body.to_s + err.to_s).include?("already exists")

      raise Error, "GitHub: cannot add branch policy #{branch} to #{target.full_name}: #{clean(err)} #{clean(body)}".strip
    end

    def default_branch(target)
      status, body, err = api("GET", "repos/#{target.full_name}")
      raise Error, "GitHub: cannot read #{target.full_name}: #{clean(err)}" unless status.zero?

      JSON.parse(body).fetch("default_branch")
    end

    # Name from the single root *.gemspec, nil if there is none.
    def detect_gem_name(target)
      status, body, err = api("GET", "repos/#{target.full_name}/contents/")
      raise Error, "GitHub: cannot list #{target.full_name}: #{clean(err)}" unless status.zero?

      gemspecs = JSON.parse(body).select { |e| e["type"] == "file" && e["name"].end_with?(".gemspec") }
      return nil if gemspecs.empty?
      if gemspecs.size > 1
        raise Error, "#{target.full_name} has #{gemspecs.size} root gemspecs (#{gemspecs.map { |g| g['name'] }.join(', ')}); " \
                     "pass the gem name explicitly"
      end

      name = gemspecs.first["name"]
      status, body, err = api("GET", "repos/#{target.full_name}/contents/#{name}", nil, accept: "application/vnd.github.raw")
      raise Error, "GitHub: cannot read #{target.full_name}/#{name}: #{clean(err)}" unless status.zero?

      parse_gemspec_name(body) || File.basename(name, ".gemspec")
    end

    def parse_gemspec_name(source)
      source.each_line do |line|
        next if line.strip.start_with?("#")

        if (m = line.match(/\A\s*(?:\w+\.)?name\s*=\s*(["'])([^"']+)\1/))
          return m[2]
        end
      end
      nil
    end

    private

    def api(method, path, payload = nil, accept: nil)
      args = ["api", "--method", method, path]
      args += ["-H", "Accept: #{accept}"] if accept
      args += ["--input", "-"] if payload
      @runner.call(args, payload ? JSON.generate(payload) : nil)
    end

    def run_gh(args, input)
      stdout, stderr, status = Open3.capture3("gh", *args, stdin_data: input.to_s)
      [status.exitstatus, stdout, stderr]
    rescue Errno::ENOENT
      raise Error, "the GitHub CLI (`gh`) is not installed"
    end

    def not_found?(err, body)
      text = "#{err} #{body}"
      text.include?("HTTP 404") || text.include?("Not Found")
    end

    def clean(text)
      text.to_s.strip.lines.first.to_s.strip
    end
  end

  # ---------------------------------------------------------- RubyGems

  class RubyGems
    Response = Struct.new(:code, :body, keyword_init: true) do
      def json
        JSON.parse(body)
      rescue JSON::ParserError, TypeError
        nil
      end
    end

    def initialize(dry_run: false, out: $stdout, env: ENV, stdin: $stdin, stderr: $stderr,
                   transport: nil, host: RUBYGEMS_HOST)
      @dry_run = dry_run
      @out = out
      @env = env
      @stdin = stdin
      @stderr = stderr
      @transport = transport || method(:http)
      @host = host
      @otp_reprompted = false
    end

    # => :created, :exists, or :gem_missing
    def create(gem, body)
      res = request_with_otp_retry("POST", "/api/v1/gems/#{escape(gem)}/trusted_publishers", body)
      case res.code
      when 200, 201 then :created
      when 404 then :gem_missing
      when 422
        return :exists if already_configured?(res) || listed?(gem, body)

        raise Error, "RubyGems: could not register trusted publisher for #{gem} (HTTP 422): #{describe(res)}"
      else
        raise Error, "RubyGems: could not register trusted publisher for #{gem} (HTTP #{res.code}): #{describe(res)}"
      end
    end

    # => :pending_created or :pending_exists
    def create_pending(gem, body)
      payload = { "rubygem_name" => gem }.merge(body)
      res = request_with_otp_retry("POST", "/api/v1/oidc/pending_trusted_publishers", payload)
      case res.code
      when 200, 201 then :pending_created
      when 404
        raise Error, "RubyGems: the pending trusted publisher API (POST /api/v1/oidc/pending_trusted_publishers) " \
                     "is not available (HTTP 404). #{gem} may not exist on rubygems.org yet; create a pending " \
                     "trusted publisher on your rubygems.org profile page instead"
      when 422
        return :pending_exists if already_configured?(res) || pending_listed?(gem, body)

        raise Error, "RubyGems: could not register pending trusted publisher for #{gem} (HTTP 422): #{describe(res)}"
      else
        raise Error, "RubyGems: could not register pending trusted publisher for #{gem} (HTTP #{res.code}): #{describe(res)}"
      end
    end

    private

    def escape(value)
      URI.encode_www_form_component(value)
    end

    def request_with_otp_retry(method, path, body)
      res = request(method, path, body)
      return res unless res.code == 401 && otp_problem?(res)

      @stderr.puts "RubyGems: #{res.body.to_s.strip.empty? ? 'OTP required or incorrect' : res.body.to_s.strip}"
      fresh = prompt_otp(retrying: true)
      raise Error, "RubyGems: OTP required and no new code entered" if fresh.nil? || fresh.empty?

      @otp = fresh
      res = request(method, path, body)
      if res.code == 401
        raise Error, "RubyGems: authentication failed after OTP retry (HTTP 401): #{describe(res)}"
      end
      res
    end

    def otp_problem?(res)
      text = res.body.to_s
      text =~ /OTP|multifactor|one-time/i || text.strip.empty?
    end

    def request(method, path, body)
      headers = {
        "Authorization" => api_key,
        "Content-Type" => "application/json",
        "Accept" => "application/json",
        "User-Agent" => "setup-trusted-publishing/#{VERSION}"
      }
      otp = current_otp
      headers["OTP"] = otp if otp && !otp.empty?
      @transport.call(method, URI.join(@host, path), headers, body ? JSON.generate(body) : nil)
    end

    def http(method, uri, headers, body)
      klass = { "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post }.fetch(method)
      req = klass.new(uri)
      headers.each { |k, v| req[k] = v }
      req.body = body if body
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                            open_timeout: 15, read_timeout: 60) { |h| h.request(req) }
      Response.new(code: res.code.to_i, body: res.body.to_s)
    rescue SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
      raise Error, "RubyGems: request failed: #{e.class}: #{e.message}"
    end

    def api_key
      return @api_key if @api_key

      key = @env["RUBYGEMS_API_KEY"].to_s.strip
      if key.empty?
        key = hidden_prompt("RubyGems API key (scope: Configure Trusted Publishers): ").to_s.strip
      end
      raise Error, "RubyGems: no API key (set RUBYGEMS_API_KEY or enter it at the prompt)" if key.empty?

      @api_key = key
    end

    def current_otp
      return @otp if defined?(@otp) && @otp

      otp = @env["RUBYGEMS_OTP"].to_s.strip
      if otp.empty? && interactive?
        otp = plain_prompt("RubyGems MFA code (leave empty if MFA is not enabled): ").to_s.strip
      end
      @otp = otp
    end

    def prompt_otp(retrying: false)
      return nil unless interactive?

      label = retrying ? "Enter a fresh 6-digit RubyGems MFA code: " : "RubyGems MFA code: "
      plain_prompt(label).to_s.strip
    end

    def interactive?
      @stdin.respond_to?(:tty?) && @stdin.tty?
    end

    def hidden_prompt(label)
      return nil unless interactive?

      @stderr.print label
      value = @stdin.respond_to?(:noecho) ? @stdin.noecho(&:gets) : @stdin.gets
      @stderr.puts
      value
    end

    def plain_prompt(label)
      @stderr.print label
      @stdin.gets
    end

    def already_configured?(res)
      res.body.to_s.include?("already been configured")
    end

    def listed?(gem, body)
      res = request("GET", "/api/v1/gems/#{escape(gem)}/trusted_publishers", nil)
      return false unless res.code == 200

      list = res.json
      list = list["trusted_publishers"] if list.is_a?(Hash)
      Array(list).any? { |entry| same_publisher?(entry, body) }
    end

    def pending_listed?(gem, body)
      res = request("GET", "/api/v1/oidc/pending_trusted_publishers", nil)
      return false unless res.code == 200

      list = res.json
      list = list["pending_trusted_publishers"] if list.is_a?(Hash)
      Array(list).any? { |entry| entry["rubygem_name"] == gem && same_publisher?(entry, body) }
    end

    def same_publisher?(entry, body)
      return false unless entry.is_a?(Hash)

      type = entry["trusted_publisher_type"] || entry.dig("trusted_publisher", "type")
      return false if type && type != PUBLISHER_TYPE

      tp = entry["trusted_publisher"].is_a?(Hash) ? entry["trusted_publisher"] : entry
      want = body["trusted_publisher"]
      %w[repository_owner repository_name workflow_filename environment
         workflow_repository_owner workflow_repository_name].all? do |key|
        normalize(tp[key]) == normalize(want[key])
      end
    end

    def normalize(value)
      value.to_s.strip.downcase.then { |v| v.empty? ? nil : v }
    end

    def describe(res)
      parsed = res.json
      text = if parsed.is_a?(Hash)
               parsed["errors"] ? parsed["errors"].to_json : (parsed["error"] || parsed).to_s
             else
               res.body.to_s
             end
      text = text.gsub(/\s+/, " ").strip
      text.length > 300 ? "#{text[0, 300]}..." : text
    end
  end
end
