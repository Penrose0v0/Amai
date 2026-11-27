"""E5 路线 (b) 的最小实测：文本 PII 模型能补上多少规则漏掉的金丝雀。

只做文本层：输入是主实验（2x→1080）里 Vision OCR 读出的逐行文本，全部是合成内容。
模型的命中用字符偏移与金丝雀对照，不涉及像素（映射回像素框的做法与规则路线相同）。

用法（在仓库之外建虚拟环境，装 gliner）：
    python route_b_gliner.py <主实验输出目录> [模型名] [--device cpu|mps]
默认模型 knowledgator/gliner-pii-edge-v1.0（Apache-2.0，英文编码器）。
模型下载到 HF_HOME 指定的位置；请求里只有模型名。
"""

import json
import re
import resource
import sys
import time
from collections import Counter, defaultdict

from gliner import GLiNER

MODE = "2x→1080"
LABELS = ["api key", "access token", "password", "secret key", "private key", "credit card number"]
THRESHOLDS = [0.3, 0.5, 0.6, 0.7, 0.8]


def classify(text: str) -> str:
    """误命中的文字属于哪一类：中日文、长得像凭据的串（哈希、UUID、长数字）、其他英文与代码。"""
    if re.search(r"[\u3040-\u30ff\u4e00-\u9fff\uff00-\uffef\u3000-\u303f]", text):
        return "中日文"
    if re.search(r"[0-9a-fA-F]{16,}|\d{8,}|[0-9a-f]{8}-[0-9a-f]{4}-|pk_live_", text):
        return "哈希 / UUID / 长数字 / 公开 key"
    return "其他英文与代码"


def main() -> None:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    device = "cpu"
    if "--device" in sys.argv:
        device = sys.argv[sys.argv.index("--device") + 1]
        args.remove(device)
    out_dir = args[0]
    model_name = args[1] if len(args) > 1 else "knowledgator/gliner-pii-edge-v1.0"

    images = [r for r in json.load(open(f"{out_dir}/images.json")) if r["mode"] == MODE]
    canaries = [r for r in json.load(open(f"{out_dir}/canaries.json")) if r["mode"] == MODE and r["visibleSecret"] >= 8]
    by_screen = defaultdict(list)
    for c in canaries:
        by_screen[c["screen"]].append(c)

    model = GLiNER.from_pretrained(model_name).to(device)
    model.eval()

    # 每张图：逐行送进模型（一行一段文本），取最低阈值的结果，其余阈值从中筛选。
    spans = {}  # screen -> [(start, end, label, score, text)]，偏移是拼接文本（换行连接）里的位置
    per_image_ms = []
    for image in images:
        lines = image["ocrText"]
        starts, offset = [], 0
        for line in lines:
            starts.append(offset)
            offset += len(line) + 1
        t0 = time.perf_counter()
        predictions = model.inference(lines, LABELS, threshold=min(THRESHOLDS), flat_ner=True, batch_size=16)
        per_image_ms.append((time.perf_counter() - t0) * 1000)
        found = []
        for start, entities in zip(starts, predictions):
            for e in entities:
                found.append((start + e["start"], start + e["end"], e["label"], e["score"], e["text"]))
        spans[image["screen"]] = found

    per_image_ms.sort()
    print(f"模型 {model_name}，设备 {device}，标签 {LABELS}")
    print(f"图 {len(images)} 张，金丝雀 {len(canaries)} 个（{MODE}）")
    print(f"每张图的模型耗时（逐行、batch 16）：p50 {per_image_ms[len(per_image_ms) // 2]:.0f} ms，"
          f"p95 {per_image_ms[int(len(per_image_ms) * 0.95)]:.0f} ms；"
          f"进程内存峰值 {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1048576:.0f} MB（含 PyTorch）")
    print()

    def pct(n, d):
        return f"{100 * n / d:.1f}%" if d else "–"

    for threshold in THRESHOLDS:
        covered = {}
        for image in images:
            mask = set()
            for s, e, _, score, _ in spans[image["screen"]]:
                if score >= threshold:
                    mask.update(range(s, e))
            covered[image["screen"]] = mask

        def hit(c, need=0.5):
            offs = c["secretOffsets"]
            if not offs:
                return False
            return sum(o in covered[c["screen"]] for o in offs) >= need * c["visibleSecret"]

        n = len(canaries)
        rule = [c for c in canaries if c["textDetected"]]
        rule_full = [c for c in canaries if c["textFull"]]
        model_hit = [c for c in canaries if hit(c)]
        model_full = [c for c in canaries if hit(c, 0.95)]
        either = [c for c in canaries if c["textDetected"] or hit(c)]
        either_full = [c for c in canaries if c["textFull"] or hit(c, 0.95)]
        missed_by_rule = [c for c in canaries if not c["textDetected"]]
        rescued = [c for c in missed_by_rule if hit(c)]
        print(f"## 阈值 {threshold}")
        print(f"规则命中 {pct(len(rule), n)}（完全 {pct(len(rule_full), n)}）；"
              f"模型命中（盖住 ≥50% 可见秘密字符）{pct(len(model_hit), n)}（≥95% {pct(len(model_full), n)}）；"
              f"两者取并集 {pct(len(either), n)}（完全 {pct(len(either_full), n)}）")
        print(f"规则未命中的 {len(missed_by_rule)} 个里，模型补上 {len(rescued)} 个（{pct(len(rescued), len(missed_by_rule))}）")
        print("| 摆法 | 总数 | 规则命中 | 模型命中 | 并集 | 规则未命中 | 其中模型补上 |")
        print("|---|---|---|---|---|---|---|")
        for placement in ["alone", "inline", "afterCJK", "clipRight", "clipLeft", "wrap"]:
            g = [c for c in canaries if c["placement"] == placement]
            gm = [c for c in g if not c["textDetected"]]
            print(f"| {placement} | {len(g)} | {pct(sum(c['textDetected'] for c in g), len(g))} | {pct(sum(hit(c) for c in g), len(g))} "
                  f"| {pct(sum(c['textDetected'] or hit(c) for c in g), len(g))} | {len(gm)} | {sum(hit(c) for c in gm)} |")
        print("| 种类 | 总数 | 规则命中 | 模型命中 | 并集 |")
        print("|---|---|---|---|---|")
        for kind in dict.fromkeys(c["kind"] for c in canaries):
            g = [c for c in canaries if c["kind"] == kind]
            print(f"| {kind} | {len(g)} | {pct(sum(c['textDetected'] for c in g), len(g))} | {pct(sum(hit(c) for c in g), len(g))} "
                  f"| {pct(sum(c['textDetected'] or hit(c) for c in g), len(g))} |")

        # 误命中：与任何金丝雀字符都不重叠的命中。
        false_spans, false_chars, plain_chars = [], 0, 0
        by_class = Counter()
        for image in images:
            canary_offsets = set(image["canaryOffsets"])
            plain_chars += sum(len(line) for line in image["ocrText"]) - len(canary_offsets)
            for s, e, label, score, text in spans[image["screen"]]:
                if score >= threshold and not any(o in canary_offsets for o in range(s, e)):
                    false_spans.append((label, text))
                    false_chars += e - s
                    by_class[classify(text)] += e - s
        print(f"误命中 {len(false_spans)} 处（每张 {len(false_spans) / len(images):.1f} 处），"
              f"占普通文字字符的 {pct(false_chars, plain_chars)}")
        print("误命中的字符按类别：" + "，".join(f"{k} {pct(v, false_chars)}" for k, v in by_class.most_common()))
        for (label, text), count in Counter((l, t[:60]) for l, t in false_spans).most_common(8):
            print(f"    {count:4d}  [{label}] {text}")
        print()


if __name__ == "__main__":
    main()
