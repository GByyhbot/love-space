"""防止调试构建能下载依赖，正式构建却遗漏 Flutter Gradle 镜像。"""
from pathlib import Path
from textwrap import dedent


def test_apk_builds_share_gradle_init():
    workflows = Path(__file__).resolve().parents[1] / '.github' / 'workflows'

    def script(name, mode):
        source = (workflows / name).read_text(encoding='utf-8')
        before, build, _ = source.partition(f'flutter build apk --{mode}')
        assert build, f'{name} 缺少 {mode} 构建'
        start = before.index('init_dir="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"')
        block = dedent(before[before.rfind('\n', 0, start) + 1:before.rindex('GRADLE')])
        assert 'love-flutter.gradle' in block
        assert 'maven-central.storage-download.googleapis.com/maven2/' in block
        assert 'gradlePluginPortal()' in block
        return block.strip()

    assert script('ci.yml', 'debug') == script('apk-release.yml', 'release')
