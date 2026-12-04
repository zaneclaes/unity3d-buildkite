#!/usr/bin/env python3
"""Build (and push) the buildkite-agent image (formerly maker-builder). Standard library only.

  ./build-agent.py              # build and push :latest and :dotnet-<sdk>
  ./build-agent.py --no-push    # build into the local docker only

Both tags point at the same image. After the build, unity.Dockerfile's BASE_IMAGE is rewritten to the
new image's digest, so the Unity lane (./build-unity.py) builds from exactly this agent image; commit
it with agent.Dockerfile. The cabin agents run the :dotnet-<sdk> tag with imagePullPolicy Always
(moongate buildkite/cabin/agent-amd64-patch.yaml), so the push plus a restart of the
buildkite-agent-amd64 StatefulSet rolls it out.

The versioned archives (buildkite-agent, AWS CLI, .NET SDK, regctl, kubectl) are downloaded once into
the cache (--cache-dir, default ~/.cache/unity3d-buildkite, or $UNITY_DOWNLOAD_CACHE) and handed to
the build as read-only contexts, so rebuilds and `buildx prune` never re-download them. With
$BUILD_ARTIFACTS_PATH set, missing archives are restored from <it>/unity3d-buildkite first and new ones
are backed up there (download_cache.py). Versions are the ARG defaults in agent.Dockerfile; bump them there.

Kory and its agent packages change often, so their layers are last. Every build rewrites KORY_TAG and
KORY_SHA256 to kory-cli's newest release, verified by GitHub's asset SHA-256, and updates the agent
packages its built-in router launches. Commit agent.Dockerfile afterwards. --no-update keeps all pins.
The existing router-acp configuration paths and credential-refresh policy remain compatible.
"""
import argparse, datetime, json, os, re, subprocess, sys, tempfile, urllib.parse, urllib.request

import download_cache

ROOT = os.path.dirname(os.path.abspath(__file__))
DOCKERFILE = 'agent.Dockerfile'
UNITY_DOCKERFILE = 'unity.Dockerfile'
REGISTRY = 'containers.oodalolly.camp'
REPOSITORY = 'buildkite-agent'
CACHE_DIR = os.environ.get('UNITY_DOWNLOAD_CACHE', os.path.expanduser('~/.cache/unity3d-buildkite'))

# Build context (`FROM scratch AS <name>` in agent.Dockerfile) -> the ARG that versions it, and the
# URLs its RUN step passes to fetch-cached. Must match agent.Dockerfile, or the build downloads (and
# fetch-cached says so in the log).
DOWNLOADS = {
    'dl-buildkite': ('BUILDKITE_VERSION', [
        'https://github.com/buildkite/agent/releases/download/v{BUILDKITE_VERSION}/'
        'buildkite-agent-linux-{BUILDKITE_ARCH}-{BUILDKITE_VERSION}.tar.gz']),
    'dl-awscli': ('AWSCLI_VERSION', [
        'https://awscli.amazonaws.com/awscli-exe-linux-x86_64-{AWSCLI_VERSION}.zip']),
    'dl-dotnet': ('DOTNET_VERSION', [
        'https://builds.dotnet.microsoft.com/dotnet/Sdk/{DOTNET_VERSION}/'
        'dotnet-sdk-{DOTNET_VERSION}-linux-{DOTNET_ARCH}.tar.gz']),
    'dl-regctl': ('REGCTL_VERSION', [
        'https://github.com/regclient/regclient/releases/download/v{REGCTL_VERSION}/regctl-linux-amd64']),
    'dl-kubectl': ('KUBECTL_VERSION', [
        'https://dl.k8s.io/release/v{KUBECTL_VERSION}/bin/linux/amd64/kubectl',
        'https://dl.k8s.io/release/v{KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256']),
}


def dockerfile_args():
    with open(os.path.join(ROOT, DOCKERFILE)) as f:
        return dict(re.findall(r'^ARG (\w+)="([^"]*)"', f.read(), re.M))


KORY_RELEASES = 'https://api.github.com/repos/hickoryai/kory-cli/releases?per_page=30'
KORY_ASSET = 'kory-x86_64-unknown-linux-gnu.tar.gz'


AGY_MANIFEST = 'https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json'


def latest_agy():
    """agy's newest Linux release, from the manifest https://antigravity.google/cli/install.sh reads: its version, the
    versioned archive URL and the archive's SHA-512."""
    with urllib.request.urlopen(AGY_MANIFEST, timeout=60) as r:
        manifest = json.load(r)
    version, url, sha512 = manifest.get('version', ''), manifest.get('url', ''), manifest.get('sha512', '')
    if not (re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version) and url.startswith('https://')
            and re.fullmatch(r'[0-9a-f]{128}', sha512)):
        raise SystemExit(f'agy: malformed release manifest {AGY_MANIFEST}')
    return version, url, sha512


def latest_kory():
    """kory-cli's newest published release (not a draft, prerelease or the moving `canary`): its tag and the Linux
    asset's SHA-256, which GitHub records as the asset digest."""
    request = urllib.request.Request(KORY_RELEASES, headers={'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=60) as r:
        releases = json.load(r)
    for release in sorted(releases, key=lambda x: x.get('published_at') or '', reverse=True):
        if release.get('draft') or release.get('prerelease') or not release.get('tag_name', '').startswith('kory-v'):
            continue
        for asset in release.get('assets', []):
            digest = asset.get('digest') or ''
            if asset.get('name') == KORY_ASSET and re.fullmatch(r'sha256:[0-9a-f]{64}', digest):
                return release['tag_name'], digest.removeprefix('sha256:')
    raise SystemExit(f'kory: no published kory-v* release carries {KORY_ASSET} with a sha256 digest')


def latest_npm(package):
    """A package's newest published version on the npm registry."""
    url = 'https://registry.npmjs.org/' + package.replace('/', '%2F') + '/latest'
    with urllib.request.urlopen(url, timeout=60) as r:
        version = json.load(r).get('version', '')
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise SystemExit(f'{package}: no release version from the npm registry')
    return version


def update_high_churn():
    """Rewrite agent.Dockerfile's high-churn ARG defaults (Kory and every agent package its presets
    launch) to their newest releases, so every build ships them and the committed file records what it shipped."""
    tag, sha256 = latest_kory()
    agy_version, agy_url, agy_sha512 = latest_agy()
    wanted = {'KORY_TAG': tag, 'KORY_SHA256': sha256,
              'AGY_VERSION': agy_version, 'AGY_URL': agy_url, 'AGY_SHA512': agy_sha512,
              # Kory needs all three agent families (operator, 2026-11-11), each exactly as its preset launches
              # it; every package tracks its newest release, and validate-agent proves all three answer a real turn.
              'CLAUDE_AGENT_ACP_VERSION': latest_npm('@agentclientprotocol/claude-agent-acp'),
              'CODEX_ACP_VERSION': latest_npm('@agentclientprotocol/codex-acp'),
              'CODEX_VERSION': latest_npm('@openai/codex'),
              'GROK_VERSION': latest_npm('@xai-official/grok')}
    path = os.path.join(ROOT, DOCKERFILE)
    with open(path) as f:
        text = f.read()
    for name, value in wanted.items():
        pattern = re.compile(rf'^(ARG {name}=")([^"]*)(")', re.M)
        current = pattern.search(text)
        if not current:
            raise SystemExit(f'{DOCKERFILE} has no ARG {name}="..." line')
        if current.group(2) != value:
            print(f'{DOCKERFILE}: {name} {current.group(2)} -> {value}')
            text = pattern.sub(lambda m: f'{m.group(1)}{value}{m.group(3)}', text, count=1)
        else:
            print(f'{DOCKERFILE}: {name} already {value}')
    with open(path, 'w') as f:
        f.write(text)


def prefetch(cache_dir, url, ctx):
    """Download url into ctx unless it is already there or in the download mirror. Writes go through
    a .part file, so a file that exists is complete. Some names (kubectl, regctl-linux-amd64) carry no version, which is why
    each context directory is per version."""
    path = os.path.join(ctx, os.path.basename(urllib.parse.urlparse(url).path))
    download_cache.restore(cache_dir, path)
    if os.path.isfile(path):
        print(f'cached: {path} ({os.path.getsize(path) / 1e6:.0f} MB)', flush=True)
        return path
    print(f'downloading {url}', flush=True)
    part = path + '.part'
    with urllib.request.urlopen(url, timeout=120) as r, open(part, 'wb') as f:
        while chunk := r.read(1 << 20):
            f.write(chunk)
    os.replace(part, path)
    return path


def stage_downloads(cache_dir, args):
    """One directory per archive and version, holding exactly that archive: a context's contents are
    part of its RUN step's cache key, so bumping one tool leaves the other layers cached."""
    contexts, files = {}, []
    for name, (version_arg, urls) in DOWNLOADS.items():
        ctx = os.path.join(cache_dir, 'agent', f'{name.removeprefix("dl-")}-{args[version_arg]}')
        os.makedirs(ctx, exist_ok=True)
        files += [prefetch(cache_dir, url.format(**args), ctx) for url in urls]
        contexts[name] = ctx
    # Before the build rather than after, so a failed build still keeps what it downloaded.
    download_cache.backup(cache_dir, files)
    return contexts


def image_digest(meta, image):
    """The built image's digest: buildx's metadata file when it reports one, else the local image's
    RepoDigests (with the containerd image store, `--load` records the same index digest a push
    publishes, so a build pushed later by other means pins the same reference)."""
    if os.path.exists(meta):
        digest = json.load(open(meta)).get('containerimage.digest')
        if digest:
            return digest
    inspect = subprocess.run(['docker', 'image', 'inspect', '--format', '{{json .RepoDigests}}', image],
                             capture_output=True, text=True)
    refs = json.loads(inspect.stdout) if inspect.returncode == 0 and inspect.stdout.strip() else []
    for ref in refs or []:
        if '@' in ref:
            return ref.split('@', 1)[1]
    return None


def pin_unity_base(ref):
    """Point unity.Dockerfile's ARG BASE_IMAGE at ref, so the Unity lane builds from this agent image."""
    path = os.path.join(ROOT, UNITY_DOCKERFILE)
    with open(path) as f:
        text = f.read()
    pattern = re.compile(r'^(ARG BASE_IMAGE=")[^"]*(")', re.M)
    if not pattern.search(text):
        raise SystemExit(f'{UNITY_DOCKERFILE} has no ARG BASE_IMAGE="..." line to pin')
    new = pattern.sub(lambda m: f'{m.group(1)}{ref}{m.group(2)}', text, count=1)
    if new == text:
        print(f'{UNITY_DOCKERFILE}: BASE_IMAGE already {ref}')
        return
    with open(path, 'w') as f:
        f.write(new)
    print(f'{UNITY_DOCKERFILE}: BASE_IMAGE pinned to {ref} (commit it with {DOCKERFILE})')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--registry', default=REGISTRY)
    p.add_argument('--tag', help='override the dated tag (:latest is always applied too)')
    p.add_argument('--no-push', action='store_true', help='load into the local docker instead of pushing')
    p.add_argument('--no-pin', action='store_true', help='leave unity.Dockerfile BASE_IMAGE as it is')
    p.add_argument('--cache-dir', default=CACHE_DIR, help='where archives are kept between builds')
    p.add_argument('--no-update', action='store_true',
                   help='build the Kory release and agent packages pinned in agent.Dockerfile')
    a = p.parse_args()

    if not a.no_update:
        update_high_churn()
    args = dockerfile_args()
    contexts = stage_downloads(a.cache_dir, args)

    tag = a.tag or f'dotnet-{args["DOTNET_VERSION"]}' # -{datetime.datetime.now(datetime.UTC):%Y%m%d}
    images = [f'{a.registry}/{REPOSITORY}:{t}' for t in (tag, 'latest')]
    with tempfile.TemporaryDirectory() as tmp:
        meta = os.path.join(tmp, 'metadata.json')
        cmd = ['docker', 'buildx', 'build', '--platform', 'linux/amd64', '--file', DOCKERFILE,
               *[arg for name, path in contexts.items() for arg in ('--build-context', f'{name}={path}')],
               '--metadata-file', meta, *[arg for image in images for arg in ('-t', image)],
               '--load' if a.no_push else '--push', '.']
        print('+', ' '.join(cmd), flush=True)
        subprocess.run(cmd, cwd=ROOT, check=True)
        digest = image_digest(meta, images[0])

    print('\n'.join(images))
    if not digest:
        print(f'no digest reported for {images[0]}; pin {UNITY_DOCKERFILE} BASE_IMAGE by hand', file=sys.stderr)
        return 1
    ref = f'{a.registry}/{REPOSITORY}@{digest}'
    print(ref)
    if not a.no_pin:
        pin_unity_base(ref)


if __name__ == '__main__':
    sys.exit(main())
