/// القوالب التي يرفعها التطبيق تلقائياً إلى مستودع GitHub الخاص (مرة واحدة).
class WorkflowTemplates {
  WorkflowTemplates._();

  static const String unpackWorkflowPath = '.github/workflows/unpack.yml';
  static const String packScriptPath = 'scripts/pack_blueprint.py';

  static const String unpackWorkflowYml = r'''name: Unpack APK Blueprint

on:
  workflow_dispatch:
    inputs:
      tag:
        description: Release tag containing the uploaded APK
        required: true
      asset_name:
        description: Uploaded APK filename
        required: true
      app_name:
        description: Display label hint
        required: false
        default: app

permissions:
  contents: write

jobs:
  unpack:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    env:
      GH_TOKEN: ${{ github.token }}

    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Install Java, Python & apktool
        run: |
          sudo apt-get update -qq
          sudo apt-get install -y -qq default-jre-headless python3 unzip curl
          curl -sSL -o /tmp/apktool.jar https://github.com/iBotPeaches/Apktool/releases/download/v2.9.3/apktool_2.9.3.jar
          echo -e '#!/bin/sh\nexec java -jar /tmp/apktool.jar "$@"' | sudo tee /usr/local/bin/apktool >/dev/null
          sudo chmod +x /usr/local/bin/apktool
          apktool --version

      - name: Download jadx (fast class inventory)
        run: |
          curl -sSL -o /tmp/jadx.zip https://github.com/skylot/jadx/releases/download/v1.5.0/jadx-1.5.0.zip
          sudo mkdir -p /opt/jadx
          sudo unzip -q -o /tmp/jadx.zip -d /opt/jadx
          sudo ln -sf /opt/jadx/bin/jadx /usr/local/bin/jadx
          jadx --version || true

      - name: Download APK from release
        env:
          TAG: ${{ inputs.tag }}
          ASSET: ${{ inputs.asset_name }}
        run: |
          mkdir -p work
          gh release download "$TAG" --pattern "$ASSET" --dir work --repo "${{ github.repository }}"
          mv "work/$ASSET" work/input.apk
          ls -lh work/input.apk

      - name: Decode resources & manifest with apktool
        run: |
          apktool d -f -s -o work/decoded work/input.apk || apktool d -f -r -s -o work/decoded work/input.apk

      - name: Extract class names with jadx (best effort)
        run: |
          timeout 240 jadx --no-res --deobf -d work/jadx_out work/input.apk >/dev/null 2>&1 || true
          mkdir -p work/meta
          if [ -d work/jadx_out/sources ]; then
            find work/jadx_out/sources -type f -name '*.java' | sed 's|work/jadx_out/sources/||' | sort > work/meta/jadx_classes.txt
          else
            touch work/meta/jadx_classes.txt
          fi
          wc -l work/meta/jadx_classes.txt

      - name: Pack organized blueprint.zip
        env:
          APP_NAME: ${{ inputs.app_name }}
        run: |
          python3 scripts/pack_blueprint.py work/decoded work/meta work/blueprint.zip "$APP_NAME"
          ls -lh work/blueprint.zip

      - name: Upload blueprint.zip to release (bypasses Actions artifact quota)
        env:
          TAG: ${{ inputs.tag }}
          ASSET: ${{ inputs.asset_name }}
        run: |
          gh release upload "$TAG" work/blueprint.zip --clobber --repo "${{ github.repository }}"
          gh release delete-asset "$TAG" "$ASSET" --yes --repo "${{ github.repository }}" || true

      - name: Cleanup failed release
        if: failure()
        env:
          TAG: ${{ inputs.tag }}
        run: |
          gh release delete "$TAG" --yes --cleanup-tag --repo "${{ github.repository }}" || true
''';

  static const String packBlueprintPy = r'''import os
import re
import sys
import zipfile
import xml.etree.ElementTree as ET

def read_text(path):
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as f:
            return f.read()
    except Exception:
        return ''

def main():
    decoded_dir, meta_dir, out_zip, app_name = sys.argv[1:5]
    manifest_path = os.path.join(decoded_dir, 'AndroidManifest.xml')
    manifest_text = read_text(manifest_path)

    pkg = 'غير محدد'
    m = re.search(r'package="([^"]+)"', manifest_text)
    if m:
        pkg = m.group(1)

    activities = []
    for am in re.finditer(r'<activity[^>]*android:name="([^"]+)"', manifest_text):
        full = am.group(1)
        short = full.split('.')[-1]
        if short and short not in activities:
            activities.append(short)

    permissions = []
    for pm in re.finditer(r'<uses-permission[^>]*android:name="([^"]+)"', manifest_text):
        perm = pm.group(1).split('.')[-1]
        if perm and perm not in permissions:
            permissions.append(perm)

    strings_ar = []
    colors = []
    for val_dir_name in ('values-ar', 'values'):
        vdir = os.path.join(decoded_dir, 'res', val_dir_name)
        if not os.path.isdir(vdir):
            continue
        sp = os.path.join(vdir, 'strings.xml')
        if os.path.isfile(sp):
            try:
                root = ET.fromstring(read_text(sp))
                for el in root.findall('string'):
                    txt = (el.text or '').strip()
                    if not txt or len(txt) > 60:
                        continue
                    if val_dir_name == 'values-ar' or re.search(r'[\u0600-\u06FF]', txt):
                        if txt not in strings_ar:
                            strings_ar.append(txt)
            except Exception:
                pass
        cp = os.path.join(vdir, 'colors.xml')
        if os.path.isfile(cp) and not colors:
            try:
                root = ET.fromstring(read_text(cp))
                for el in root.findall('color'):
                    name = el.attrib.get('name', '')
                    val = (el.text or '').strip()
                    if val.startswith('#') and len(colors) < 20:
                        colors.append(f'{name}: {val}')
            except Exception:
                pass

    classes_path = os.path.join(meta_dir, 'jadx_classes.txt')
    all_classes = [l.strip() for l in read_text(classes_path).splitlines() if l.strip()]
    interesting_classes = [
        c for c in all_classes
        if not c.startswith(('android/', 'androidx/', 'kotlin/', 'kotlinx/', 'com/google/', 'java/', 'javax/', 'okhttp3/', 'retrofit2/'))
    ]

    assets_list = []
    assets_dir = os.path.join(decoded_dir, 'assets')
    if os.path.isdir(assets_dir):
        for root, _, files in os.walk(assets_dir):
            for fn in sorted(files):
                rel = os.path.relpath(os.path.join(root, fn), decoded_dir).replace('\\', '/')
                assets_list.append(rel)

    report = [
        f'# تقرير تحليل APK: {app_name}',
        '',
        f'- **اسم الحزمة:** `{pkg}`',
        f'- **عدد الشاشات (Activities):** {len(activities)}',
        f'- **عدد الأصول داخل `assets/`:** {len(assets_list)}',
        f'- **عدد كلاسات التطبيق المكتشفة (jadx):** {len(interesting_classes)}',
        '',
    ]
    if activities:
        report.append('## الشاشات والأنشطة (Activities)')
        report.extend(f'- `{a}`' for a in activities[:40])
        report.append('')
    if colors:
        report.append('## الألوان المستخرجة (`colors.xml`)')
        report.extend(f'- `{c}`' for c in colors[:20])
        report.append('')
    if strings_ar:
        report.append('## أبرز النصوص العربية (`strings.xml`)')
        report.extend(f'- {s}' for s in strings_ar[:50])
        report.append('')
    if permissions:
        report.append('## الأذونات (`uses-permission`)')
        report.extend(f'- `{p}`' for p in permissions[:30])
        report.append('')
    if assets_list:
        report.append('## ملفات الأصول (`assets/`)')
        report.extend(f'- `{a}`' for a in assets_list[:60])
        report.append('')

    prompt = [
        f'أريد بناء تطبيق Flutter عربي RTL حقيقي ومنظم مستوحى من "{app_name}" (الحزمة المرجعية: {pkg}).',
        '',
        'قواعد مهمة جداً للنسخة الأولى:',
        '- الحد الأقصى لشريط التنقل السفلي هو 3 إلى 4 تبويبات فقط (لا تزد عن 4 تبويبات).',
        '- كل شاشة وزر يجب أن يؤدي وظيفة حقيقية بمنطق فعلي وبيانات واضحة.',
        '- ممنوع استخدام نوافذ AlertDialog وصفية فارغة أو رسائل «قريباً» أو «جاري فتح».',
        '- ممنوع إنشاء placeholder_screen.dart مشترك أو عداد + / - وهمي.',
        '- تصميم Material 3 متناسق مع RTL كامل.',
        '',
    ]
    if colors:
        prompt.append('ألوان مقترحة مستخرجة من التطبيق الأصلي:')
        prompt.append(' | '.join(colors[:6]))
        prompt.append('')
    if activities:
        prompt.append('أبرز الشاشات المرجعية (اختر أهم 3–4 أقسام فقط للنسخة الأولى):')
        prompt.extend(f'- {a}' for a in activities[:15])
        prompt.append('')
    if strings_ar:
        prompt.append('مصطلحات وعناوين عربية من التطبيق الأصلي:')
        prompt.append(' | '.join(strings_ar[:25]))
        prompt.append('')
    if assets_list:
        prompt.append('أبرز ملفات الأصول المتاحة:')
        prompt.extend(f'- {a}' for a in assets_list[:15])

    report_txt = '\n'.join(report) + '\n'
    prompt_txt = '\n'.join(prompt).strip() + '\n'

    max_asset_bytes = 25 * 1024 * 1024
    written_assets_bytes = 0

    with zipfile.ZipFile(out_zip, 'w', zipfile.ZIP_DEFLATED) as zf:
        zf.writestr('REPORT.md', report_txt.encode('utf-8'))
        zf.writestr('PROMPT.txt', prompt_txt.encode('utf-8'))
        if os.path.isfile(manifest_path):
            zf.write(manifest_path, 'AndroidManifest.xml')
        if interesting_classes:
            zf.writestr('jadx_classes.txt', '\n'.join(interesting_classes[:500]).encode('utf-8'))

        for val_dir_name in ('values-ar', 'values'):
            vdir = os.path.join(decoded_dir, 'res', val_dir_name)
            if not os.path.isdir(vdir):
                continue
            for fn in ('strings.xml', 'colors.xml', 'styles.xml', 'themes.xml'):
                fp = os.path.join(vdir, fn)
                if os.path.isfile(fp):
                    zf.write(fp, f'decoded_values/{val_dir_name}/{fn}')

        if os.path.isdir(assets_dir):
            for root, _, files in os.walk(assets_dir):
                for fn in sorted(files):
                    fp = os.path.join(root, fn)
                    sz = os.path.getsize(fp)
                    if written_assets_bytes + sz > max_asset_bytes:
                        continue
                    rel = os.path.relpath(fp, decoded_dir).replace('\\', '/')
                    zf.write(fp, rel)
                    written_assets_bytes += sz

if __name__ == '__main__':
    main()
''';
}
