import io
import json
import tarfile

import pytest

from prime.practice import compare, read_rows, package, SCHEDULE
from prime.curve_pack import select


def synthetic(home):
    folder = home / "Learning/parker"
    folder.mkdir(parents=True)
    for i in range(24):
        (folder / f"{i:02}.clip").write_bytes(f"calibration {i}\n".encode() + bytes([i])*7744*5)
    index = 24
    for day, block in enumerate(SCHEDULE.read_text().strip().split("\n\n"), 1):
        for n, phrase in enumerate(block.splitlines()):
            path = home / f"Practice-v1/session-{day}/take-{n}"
            path.mkdir(parents=True)
            (path / "metadata.json").write_text(json.dumps(dict(accepted=True, mode="silent", session=day,
                index=n, phrase=phrase, observations=[{}]*20, split="train" if day <= 2 else "evaluation")))
            with (path / "wide.gray").open("wb") as f:
                f.truncate(20 * 128 * 128)
            with (path / "native.gray").open("wb") as f:
                f.write(bytes([index]))
                f.truncate(20 * 88 * 88)
            index += 1


def test_sealed_package_has_no_review_clips(tmp_path):
    synthetic(tmp_path)
    train, test = read_rows(tmp_path, evaluation=True)
    assert len(train) == 160 and len(test) == 80
    assert "calibration 3" not in {t for t,_ in train}
    with tarfile.open(fileobj=io.BytesIO(package(train))) as archive:
        assert len(archive.getnames()) == 162
        assert set(json.loads(archive.extractfile("fit/targets.json").read())) == {t for t,_ in train}
        assert all(archive.extractfile(f"fit/{i}.gray").read() == data for i, (_, data) in enumerate(train))
    metadata = tmp_path / "Practice-v1/session-3/take-0/metadata.json"
    metadata.write_text("{}")
    assert read_rows(tmp_path)[0] == train
    with pytest.raises(ValueError):
        read_rows(tmp_path, evaluation=True)
    (tmp_path / "Practice-v1/session-1/take-2/native.gray").write_bytes(train[0][1])
    with pytest.raises(ValueError):
        read_rows(tmp_path)


def test_promotion_requires_both_sessions_and_better_than_best():
    ref = ["one two three"] * 80
    wrong = ["one two"] * 80
    def run(candidate):
        return compare(ref, dict(personal=wrong, stock=wrong, research=wrong, candidate=candidate))
    assert run(ref)["eligible"]
    assert not run(wrong)["eligible"]
    assert not run(ref[:40] + wrong[40:])["eligible"]
    with pytest.raises(ValueError):
        run(wrong[:50])


def test_dose_selection_balances_sessions_and_is_nested(tmp_path):
    rows = [dict(id=f"train_{i:05}", reference=str(i)) for i in range(800)]
    (tmp_path / "manifest.json").write_text(json.dumps(rows))
    group = select(tmp_path,"train",16,10)
    assert group[:32] == select(tmp_path,"train",16,2)
    assert len({r["id"] for r in group}) == 160
    assert [int(r["id"][6:])//50 for r in group] == list(range(16))*10
    with pytest.raises(ValueError):
        select(tmp_path, "test",16,10)


def test_quick_fit_does_not_need_extended_sessions_or_leak_holdouts(tmp_path):
    from prime.practice import quick_scores
    import shutil
    synthetic(tmp_path)
    for n in range(16, 71):
        shutil.rmtree(tmp_path / f"Practice-v1/session-1/take-{n}")
    for n in (2, 3, 4):
        shutil.rmtree(tmp_path / f"Practice-v1/session-{n}")
    train, test = read_rows(tmp_path, quick=True, evaluation=True)
    assert len(train) == 28 and len(test) == 12
    assert [t for t, _ in test[:6]] == [f"calibration {i}" for i in range(3, 24, 4)]
    assert read_rows(tmp_path, quick=True) == (train, [])
    with tarfile.open(fileobj=io.BytesIO(package(train, quick=True))) as archive:
        assert len(archive.getnames()) == 30
        assert not set(json.loads(archive.extractfile("fit/targets.json").read())) & {t for t,_ in test}
    ref = [t for t, _ in test]
    result = quick_scores(ref, {"candidate": ref})
    assert result["practice"]["models"]["candidate"]["exact"] == 6
    assert not result["eligible"]
    with pytest.raises(ValueError):
        read_rows(tmp_path)
