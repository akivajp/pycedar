"""Tests for the ``pycedar.dict`` high level API.

(``pycedar.dict`` の高水準 API に対するテスト)
"""

import errno
import os
import pickle
import random
import string
import subprocess
import sys
import tempfile
from decimal import Decimal
from fractions import Fraction

import pytest

import pycedar


def test_dict_crud_and_iteration():
    trie = pycedar.dict()
    trie['nineteen'] = 19
    trie['twenty'] = 20
    trie['twenty one'] = 21

    assert len(trie) == 3
    assert trie['twenty'] == 20
    assert trie.get('missing') == -1
    assert trie.get('missing', None) is None
    assert set(trie) == {'nineteen', 'twenty', 'twenty one'}
    assert dict(trie.items()) == {
        'nineteen': 19,
        'twenty': 20,
        'twenty one': 21,
    }

    del trie['twenty']
    assert 'twenty' not in trie
    with pytest.raises(KeyError):
        _ = trie['twenty']


def test_prefix_queries_and_zero_results():
    trie = pycedar.dict()
    trie['a'] = 1
    trie['ab'] = 2
    trie['abc'] = 3

    assert list(trie.find_keys('a')) == ['a', 'ab', 'abc']
    assert list(trie.find_keys('missing')) == []
    assert trie.trie.common_prefix_predict('missing') == []
    assert trie.trie.common_prefix_search('missing') == []
    matches = trie.trie.common_prefix_search('abcd')
    assert [item[0] for item in matches] == ['a', 'ab', 'abc']
    assert [item[1] for item in matches] == [1, 2, 3]


def test_unicode_and_bytes_tries():
    text_trie = pycedar.dict()
    text_trie['中文'] = 1
    text_trie['中国'] = 2
    assert set(text_trie.find_keys('中')) == {'中文', '中国'}

    bytes_trie = pycedar.dict(bytes)
    bytes_trie[b'cedar'] = 3
    assert bytes_trie[b'cedar'] == 3
    assert bytes_trie.root is not None
    assert list(bytes_trie.find_keys(b'ced')) == [b'cedar']


def test_empty_keys_are_rejected():
    trie = pycedar.dict()
    with pytest.raises(KeyError):
        trie[''] = 1


def test_clear_reuses_the_trie():
    trie = pycedar.dict()
    trie['before'] = 1

    trie.clear()
    trie['after'] = 2

    assert list(trie.items()) == [('after', 2)]


def test_save_load_round_trip_and_missing_file(tmp_path):
    trie = pycedar.dict()
    trie['nineteen'] = 19
    trie['twenty'] = 20
    data_path = tmp_path / 'words.dat'

    assert trie.save(str(data_path)) == 0
    restored = pycedar.dict()
    assert restored.load(str(data_path)) == 0
    assert dict(restored.items()) == dict(trie.items())

    before = dict(restored.items())
    assert restored.load(str(tmp_path / 'missing.dat')) == -1
    assert dict(restored.items()) == before


def test_randomized_mapping_agrees_with_python_dict():
    randomizer = random.Random(0)
    expected = {}
    trie = pycedar.dict()
    alphabet = string.ascii_lowercase

    for index in range(1000):
        key = ''.join(randomizer.choices(alphabet, k=randomizer.randint(1, 20)))
        expected[key] = index
        trie[key] = index

    assert len(trie) == len(expected)
    assert dict(trie.items()) == expected


### package metadata (パッケージメタデータ)

def test_version_is_exposed():
    """``__version__`` must be a usable version string. (版文字列が公開されていること)"""
    assert isinstance(pycedar.__version__, str)
    assert pycedar.__version__
    # 'unknown' is the documented fallback for a non-installed in-place build.
    # (未インストールの in-place ビルドでは 'unknown' になる仕様)
    if pycedar.__version__ != 'unknown':
        assert pycedar.__version__[0].isdigit()


### constructor (コンストラクタ)

def test_dict_rejects_unsupported_key_type():
    with pytest.raises(TypeError):
        pycedar.dict(int)


def test_dict_exposes_its_key_type():
    assert pycedar.dict().type is str
    assert pycedar.dict(bytes).type is bytes


def test_root_node_is_available_for_every_key_type():
    """Regression: ``root`` used to be assigned only on the ``str`` branch.

    (回帰テスト: ``root`` が ``str`` 分岐でしか代入されていなかった不具合)
    """
    for key_type, key in ((str, 'cedar'), (bytes, b'cedar')):
        trie = pycedar.dict(key_type)
        trie[key] = 1
        assert trie.root is not None
        # These all go through ``root`` and used to raise for bytes.
        # (いずれも ``root`` 経由。bytes では従来例外になっていた)
        assert list(trie.items()) == [(key, 1)]
        assert list(trie.keys()) == [key]
        assert list(trie.values()) == [1]
        assert [n.key() for n in trie.nodes()] == [key]


### key / value handling (キーと値の扱い)

def test_key_type_is_enforced():
    text = pycedar.dict()
    raw = pycedar.dict(bytes)

    with pytest.raises(TypeError):
        text[b'bytes key'] = 1
    with pytest.raises(TypeError):
        raw['text key'] = 1


@pytest.mark.parametrize('call', [
    lambda d, key: d.get(key),
    lambda d, key: d.set(key, 1),
    lambda d, key: d.setdefault(key, 1),
    lambda d, key: d.update(key, 1),
    lambda d, key: d.get_node(key),
])
def test_accessors_reject_the_wrong_key_type(call):
    """These used to be typed with a fused ``str``/``bytes`` parameter.

    (これらは以前 fused 型で宣言されており、型検査を dispatch が担っていた)

    The fused declaration was dropped for speed, so the check now happens in the
    trie below; this pins that it still happens.
    (高速化のため fused 宣言を外したので、検査が維持されていることを固定する)
    """
    text = pycedar.dict()
    raw = pycedar.dict(bytes)

    with pytest.raises(TypeError):
        call(text, b'bytes key')
    with pytest.raises(TypeError):
        call(raw, 'text key')
    with pytest.raises(TypeError):
        call(text, 123)


def test_values_must_be_c_int_sized_integers():
    trie = pycedar.dict()

    trie['max'] = 2 ** 31 - 1
    assert trie['max'] == 2 ** 31 - 1

    with pytest.raises(OverflowError):
        trie['too big'] = 2 ** 31
    with pytest.raises(TypeError):
        trie['not an int'] = 'x'


@pytest.mark.parametrize('reserved', [
    pycedar.base_trie.NO_VALUE,     # -1
    pycedar.base_trie.NO_PATH,      # -2
])
def test_reserved_values_are_rejected(reserved):
    """cedar's sentinels cannot be stored, through any writer.

    (cedar の番兵値はどの書き込み経路からも格納できない)

    Before 0.3.0 they were accepted and silently corrupted the trie: ``-1``
    made a key invisible to every lookup while leaving it visible to
    iteration, and ``-2`` ended traversal early, hiding every key after it.
    (0.3.0 以前は受け付けてしまい、-1 は検索から不可視、-2 は走査を打ち切っていた)
    """
    trie = pycedar.dict()

    for write in (lambda: trie.__setitem__('key', reserved),
                  lambda: trie.set('key', reserved),
                  lambda: trie.setdefault('key', reserved)):
        with pytest.raises(ValueError):
            write()

    # Nothing was stored by the rejected writes. (拒否された書き込みは何も残さない)
    assert 'key' not in trie
    assert len(trie) == 0


def test_update_rejects_a_delta_that_lands_on_a_reserved_value():
    """The result is what matters, not the delta.

    (判定対象はデルタではなく加算結果)
    """
    trie = pycedar.dict()
    trie['counter'] = 1

    with pytest.raises(ValueError):
        trie.update('counter', -3)          # 1 + (-3) == -2

    # The delta is rolled back, so the value is untouched.
    # (デルタは巻き戻され、値は元のまま)
    assert trie['counter'] == 1

    # Any result that is not reserved goes through.
    # (予約値でない結果なら通る)
    assert trie.update('counter', -4) == -3


@pytest.mark.parametrize('key_type, key', [(str, 'a\x00b'), (bytes, b'a\x00b')])
def test_keys_containing_a_nul_byte_are_rejected(key_type, key):
    """cedar terminates its tail entries with NUL, so such a key corrupts it.

    (cedar は tail の要素を NUL で終端するため、この種のキーは構造を壊す)

    Before 0.4.0 the write was accepted. It did not merely read back wrong:
    inserting one and then inserting a key sharing its prefix corrupted memory
    and crashed the interpreter with SIGSEGV.
    (0.4.0 以前は受理されていた。読み出しが狂うだけでなく、接頭辞を共有する
     キーを続けて入れるとメモリ破壊で SIGSEGV に至っていた)
    """
    trie = pycedar.dict(key_type)

    for write in (lambda: trie.__setitem__(key, 1),
                  lambda: trie.set(key, 1),
                  lambda: trie.setdefault(key, 1),
                  lambda: trie.update(key, 1)):
        with pytest.raises(ValueError):
            write()

    assert len(trie) == 0


def test_the_sequence_that_used_to_segfault_now_raises():
    """Pins the exact reproduction of the crash. (クラッシュ再現手順を固定する)"""
    trie = pycedar.dict()

    with pytest.raises(ValueError):
        trie['a\x00b'] = 7
    # The second insert shares the prefix; this is what used to corrupt memory.
    # (接頭辞を共有する2件目の挿入がメモリ破壊の引き金だった)
    trie['ac'] = 8

    assert trie['ac'] == 8
    assert dict(trie.items()) == {'ac': 8}


def test_other_values_including_negatives_round_trip():
    trie = pycedar.dict()
    values = (-2 ** 31, -3, 0, 1, 2 ** 31 - 1)
    for index, value in enumerate(values):
        trie['key %d' % index] = value

    # Rejecting the sentinels is what makes these two agree for every input.
    # (番兵値を拒否するからこそ len() と走査結果が常に一致する)
    assert len(trie) == len(values)
    assert len(list(trie.items())) == len(values)
    assert sorted(trie.values()) == sorted(values)


def test_the_not_found_marker_can_no_longer_collide_with_a_stored_value():
    """``get`` returning ``NO_VALUE`` is now unambiguous. (戻り値が一意に定まる)"""
    trie = pycedar.dict()
    trie['present'] = 5
    assert trie.get('absent') == pycedar.base_trie.NO_VALUE
    with pytest.raises(ValueError):
        trie['impostor'] = pycedar.base_trie.NO_VALUE


def test_zero_is_a_valid_value():
    trie = pycedar.dict()
    trie['zero'] = 0
    assert 'zero' in trie
    assert trie['zero'] == 0


### accessors (アクセサ)

def test_set_and_get_helpers():
    trie = pycedar.dict()
    assert trie.set('twenty', 20) == 20
    assert trie.get('twenty') == 20
    assert trie.get('missing') == pycedar.base_trie.NO_VALUE
    assert trie.get('missing', 'fallback') == 'fallback'


def test_setdefault_only_sets_once():
    trie = pycedar.dict()
    assert trie.setdefault('eighteen', 18) == 18
    assert trie.setdefault('eighteen', 99) == 18
    assert trie['eighteen'] == 18


def test_update_accumulates_a_delta():
    trie = pycedar.dict()
    assert trie.update('counter') == 0       # registers with value 0 (値0で登録)
    assert trie.update('counter', 5) == 5
    assert trie.update('counter', 3) == 8
    assert trie['counter'] == 8


def test_deleting_a_missing_key_raises():
    trie = pycedar.dict()
    trie['present'] = 1
    with pytest.raises(KeyError):
        del trie['absent']


def test_empty_key_is_rejected_by_every_writer():
    trie = pycedar.dict()
    for write in (lambda: trie.set('', 1),
                  lambda: trie.update('', 1),
                  lambda: trie.__setitem__('', 1)):
        with pytest.raises(KeyError):
            write()


### traversal (走査)

def test_find_variants_share_the_same_prefix_scope():
    trie = pycedar.dict()
    for key, value in (('twenty', 20), ('twenty one', 21), ('twenty two', 22), ('thirty', 30)):
        trie[key] = value

    assert list(trie.find('twenty')) == [('twenty', 20), ('twenty one', 21), ('twenty two', 22)]
    assert list(trie.find_keys('twenty')) == ['twenty', 'twenty one', 'twenty two']
    assert list(trie.find_values('twenty')) == [20, 21, 22]
    # An empty prefix scans everything. (空の接頭辞は全件走査)
    assert len(list(trie.find(''))) == 4


def test_empty_dict_traversal_yields_nothing():
    trie = pycedar.dict()
    assert list(trie) == []
    assert list(trie.items()) == []
    assert list(trie.keys()) == []
    assert list(trie.values()) == []
    assert list(trie.nodes()) == []
    assert list(trie.find('anything')) == []
    assert len(trie) == 0
    assert bool(trie) is False


def test_get_node_returns_none_for_non_terminal_prefixes():
    trie = pycedar.dict()
    trie['twenty'] = 20
    trie['twenty one'] = 21

    assert trie.get_node('twenty').value() == 20
    # 'twenty ' is a valid path but carries no value. (経路はあるが値を持たない)
    assert trie.get_node('twenty ') is None
    assert trie.get_node('nothing like this') is None


def test_nodes_can_be_traversed_relative_to_a_subtree():
    trie = pycedar.dict()
    for key, value in (('twenty', 20), ('twenty two', 22), ('twenty three', 23)):
        trie[key] = value

    root = trie.get_node('twenty')
    # Keys from a sub-node are relative to that node. (部分木からのキーは相対表現)
    assert sorted(n.key() for n in root.find_nodes(' t')) == [' three', ' two']


### round trip (永続化)

def test_save_and_load_preserve_unicode_keys(tmp_path):
    trie = pycedar.dict()
    trie['日本語'] = 1
    trie['日本'] = 2
    path = tmp_path / 'ja.dat'

    assert trie.save(str(path)) == 0
    restored = pycedar.dict()
    assert restored.load(str(path)) == 0
    assert dict(restored.items()) == {'日本': 2, '日本語': 1}


def test_save_to_an_unwritable_path_reports_failure(tmp_path):
    trie = pycedar.dict()
    trie['key'] = 1
    # cedar reports I/O failures through the return code, not an exception.
    # (cedar は I/O 失敗を例外ではなく戻り値で通知する)
    assert trie.save(str(tmp_path / 'missing dir' / 'x.dat')) == -1


def test_loading_a_corrupt_file_is_reported_and_leaves_the_trie_usable(tmp_path):
    path = tmp_path / 'garbage.dat'
    path.write_bytes(b'this is not a cedar image')

    trie = pycedar.dict()
    assert trie.load(str(path)) == -1
    # The instance must remain usable afterwards. (失敗後もインスタンスは使用可能)
    trie['still works'] = 1
    assert trie['still works'] == 1


def test_load_merges_into_an_existing_trie(tmp_path):
    """``load`` replaces the trie image, then new keys can be added.

    (``load`` はトライ像を置き換え、その後に追記できる)
    """
    source = pycedar.dict()
    source['nineteen'] = 19
    path = tmp_path / 'merge.dat'
    assert source.save(str(path)) == 0

    target = pycedar.dict()
    target['eighteen'] = 18
    assert target.load(str(path)) == 0
    assert dict(target.items()) == {'nineteen': 19}

    target.setdefault('eighteen', 18)
    assert dict(target.items()) == {'eighteen': 18, 'nineteen': 19}


### randomized consistency (ランダム整合性)

def test_randomized_insert_and_delete_agrees_with_python_dict():
    randomizer = random.Random(1234)
    expected = {}
    trie = pycedar.dict()
    alphabet = string.ascii_lowercase[:6]

    for index in range(2000):
        key = ''.join(randomizer.choices(alphabet, k=randomizer.randint(1, 8)))
        if randomizer.random() < 0.3 and expected:
            victim = randomizer.choice(list(expected))
            del expected[victim]
            del trie[victim]
        else:
            # Offset by 1 so that no value hits the reserved sentinels.
            # (番兵値に当たらないよう 1 以上にずらす)
            expected[key] = index + 1
            trie[key] = index + 1

    assert len(trie) == len(expected)
    assert dict(trie.items()) == expected


def test_readme_example_still_behaves_as_documented(tmp_path):
    """Pins the exact sequence shown in the README. (README の例を固定する)"""
    d = pycedar.dict()
    assert len(d) == 0
    assert bool(d) is False
    assert list(d) == []

    d['nineteen'] = 19
    d.set('twenty', 20)
    d['twenty one'] = 21
    d['twenty two'] = 22
    d['twenty three'] = 23
    d['twenty four'] = 24

    assert len(d) == 6
    assert bool(d) is True
    assert list(d) == [
        'nineteen', 'twenty', 'twenty four',
        'twenty one', 'twenty three', 'twenty two',
    ]
    assert list(d.values()) == [19, 20, 24, 21, 23, 22]
    assert d['twenty four'] == 24
    assert 'twenty four' in d

    del d['twenty four']
    assert 'twenty four' not in d
    assert d.get('twenty three') == 23
    assert d.get('twenty four') == -1
    assert d.get('twenty four', None) is None

    assert list(d.find('tw')) == [
        ('twenty', 20), ('twenty one', 21),
        ('twenty three', 23), ('twenty two', 22),
    ]
    assert list(d.find('twenty t')) == [('twenty three', 23), ('twenty two', 22)]
    assert list(d.find_keys('twenty')) == [
        'twenty', 'twenty one', 'twenty three', 'twenty two',
    ]
    assert list(d.find_values('twenty')) == [20, 21, 23, 22]

    n = d.get_node('twenty')
    assert n.key() == 'twenty'
    assert n.value() == 20
    assert [child.key() for child in n.find_nodes(' t')] == [' three', ' two']
    assert d.get_node('twenty ') is None

    path = tmp_path / 'test.dat'
    assert d.save(str(path)) == 0
    d2 = pycedar.dict()
    assert d2.setdefault('eighteen', 18) == 18
    assert list(d2.items()) == [('eighteen', 18)]
    assert d2.load(str(path)) == 0
    assert list(d2.items()) == [
        ('nineteen', 19), ('twenty', 20), ('twenty one', 21),
        ('twenty three', 23), ('twenty two', 22),
    ]
    assert d2.setdefault('eighteen', 18) == 18
    assert list(d2.items()) == [
        ('eighteen', 18), ('nineteen', 19), ('twenty', 20),
        ('twenty one', 21), ('twenty three', 23), ('twenty two', 22),
    ]


def test_pop():
    trie = pycedar.dict()
    trie['apple'] = 1
    trie['banana'] = 2

    assert trie.pop('apple') == 1
    assert 'apple' not in trie
    # missing key without a default raises KeyError (既定値を省略した場合は KeyError)
    with pytest.raises(KeyError):
        trie.pop('apple')
    # with a default it is returned instead (既定値を渡すとその値が返る)
    assert trie.pop('apple', 'missing') == 'missing'
    assert trie.pop('apple', None) is None
    # a falsy default must not be confused with the omitted one
    # (偽値のデフォルトは省略と混同されない)
    assert trie.pop('apple', 0) == 0


def test_popitem_returns_sorted_order_first():
    trie = pycedar.dict()
    trie['banana'] = 2
    trie['apple'] = 1
    trie['cherry'] = 3

    assert trie.popitem() == ('apple', 1)
    assert 'apple' not in trie
    assert trie.popitem() == ('banana', 2)
    assert trie.popitem() == ('cherry', 3)
    assert len(trie) == 0
    # empty trie raises KeyError (空のトライでは KeyError)
    with pytest.raises(KeyError):
        trie.popitem()


def test_dumps_loads_roundtrip():
    trie = pycedar.dict()
    trie['apple'] = 1
    trie['applet'] = 2
    trie['中文'] = 3

    image = trie.dumps()
    other = pycedar.dict()
    assert other.loads(image) == 0
    assert dict(other.items()) == dict(trie.items())
    # loads() replaces the whole contents (loads() は中身を丸ごと置き換える)
    other.setdefault('eighteen', 18)
    assert other.loads(image) == 0
    assert list(other.items()) == [('apple', 1), ('applet', 2), ('中文', 3)]


def test_dumps_loads_bytes_dict_and_empty_trie():
    bytes_trie = pycedar.dict(bytes)
    bytes_trie[b'cedar'] = 3
    image = bytes_trie.dumps()

    rebuilt = pycedar.dict(bytes)
    assert rebuilt.loads(image) == 0
    assert rebuilt[b'cedar'] == 3
    assert rebuilt.type is bytes

    empty = pycedar.dict()
    image = empty.dumps()
    rebuilt = pycedar.dict()
    assert rebuilt.loads(image) == 0
    assert len(rebuilt) == 0


def test_dumps_matches_the_file_format():
    trie = pycedar.dict()
    trie['apple'] = 1

    image = trie.dumps()
    # The image loads through the file path, and a file saved by save() loads
    # through loads(). (イメージは load() で読める。save() のファイルも loads() で
    #  読める。両者は相互運用できる)
    with tempfile.TemporaryDirectory() as tmpdir:
        path = os.path.join(tmpdir, 'test.dat')
        with open(path, 'wb') as fp:
            fp.write(image)
        rebuilt = pycedar.dict()
        assert rebuilt.load(path) == 0
        assert rebuilt['apple'] == 1

        with open(path, 'wb') as fp:
            assert trie.save(path) == 0
        rebuilt = pycedar.dict()
        assert rebuilt.loads(open(path, 'rb').read()) == 0
        assert rebuilt['apple'] == 1


def test_loads_rejects_malformed_images():
    trie = pycedar.dict()
    trie['apple'] = 1
    # a malformed image is rejected without touching the contents, unlike a
    # failed load(), which leaves the trie empty
    # (不正なイメージは中身に触れずに拒否される。load() と異なり中身は保持される)
    assert trie.loads(b'') == -1
    assert trie.loads(b'\x00\x00\x00\x00') == -1
    assert trie['apple'] == 1
    assert len(trie) == 1
    # the instance keeps working afterwards (インスタンスはそのまま使える)
    trie['after'] = 2
    assert trie['after'] == 2


def test_pickle_roundtrip():
    import copy
    trie = pycedar.dict()
    trie['apple'] = 1
    trie['中文'] = 2

    rebuilt = pickle.loads(pickle.dumps(trie))
    assert rebuilt.type is str
    assert dict(rebuilt.items()) == dict(trie.items())
    # the rebuilt dict enforces the same key type (復元後も同じ型検査が働く)
    with pytest.raises(TypeError):
        rebuilt[b'bytes key'] = 3

    bytes_trie = pycedar.dict(bytes)
    bytes_trie[b'cedar'] = 3
    rebuilt = pickle.loads(pickle.dumps(bytes_trie))
    assert rebuilt.type is bytes
    assert rebuilt[b'cedar'] == 3

    # the low level tries pickle too (低水準のトライも pickle 化できる)
    trie = pycedar.str_trie()
    trie.set('apple', 1)
    rebuilt = pickle.loads(pickle.dumps(trie))
    assert rebuilt.exact_match_search('apple')[0] == 1


class _Named(pycedar.dict):
    """A subclass with an attribute, a slot and required arguments.

    (属性、スロット、必須の引数を持つサブクラス)
    """

    __slots__ = ('slot', 'unset', '__dict__')

    def __new__(cls, name, type):
        return super().__new__(cls, type)

    def __init__(self, name, type):
        self.name = name
        self.slot = [name]


class _Plain(pycedar.dict):
    pass


class _Stateful(pycedar.dict):
    def __getstate__(self):
        return {'saved': self.name}

    def __setstate__(self, state):
        self.name = state['saved'] + ' restored'


class _NamedTrie(pycedar.str_trie):
    pass


class _WrittenBy064:
    """Pickles as a subclass of pycedar.dict did up to 0.6.4.

    (0.6.4 までの pycedar.dict のサブクラスと同じ pickle になる)
    """

    def __init__(self, d):
        self.args = (d.type, d.dumps())

    def __reduce__(self):
        return pycedar._dict_from_image, self.args


def _duplicates(obj):
    """Copies of ``obj`` made in every supported way. (対応する全方法での複製)"""
    import copy
    yield copy.copy(obj)
    yield copy.deepcopy(obj)
    for protocol in range(pickle.HIGHEST_PROTOCOL + 1):
        yield pickle.loads(pickle.dumps(obj, protocol))


@pytest.mark.parametrize('key_type, key', [(str, 'key'), (bytes, b'key')])
def test_subclasses_keep_their_type_and_attributes(key_type, key):
    """They used to come back as a bare pycedar.dict. (型も属性も失われていた)"""
    named = _Named('first', key_type)
    named[key] = 1
    named.extra = {'a': 1}
    for restored in _duplicates(named):
        assert type(restored) is _Named
        assert restored.type is key_type
        assert (restored.name, restored.slot, restored.extra) == ('first', ['first'], {'a': 1})
        assert not hasattr(restored, 'unset')
        assert dict(restored.items()) == {key: 1}

    plain = _Plain(key_type)
    plain[key] = 2
    for restored in _duplicates(plain):
        assert type(restored) is _Plain
        assert restored.__dict__ == {}
        assert dict(restored.items()) == {key: 2}


def test_subclasses_can_customize_their_state():
    d = _Stateful()
    d['key'] = 1
    d.name = 'name'
    for restored in _duplicates(d):
        assert type(restored) is _Stateful
        assert restored.name == 'name restored'
        assert restored['key'] == 1


def test_trie_subclasses_keep_their_attributes():
    trie = _NamedTrie()
    trie.set('key', 1)
    trie.name = 'name'
    for restored in _duplicates(trie):
        assert type(restored) is _NamedTrie
        assert restored.name == 'name'
        assert restored.exact_match_search('key')[0] == 1


def test_pickles_stay_compatible_with_earlier_versions():
    d = pycedar.dict()
    d['key'] = 1
    restored = pickle.loads(pickle.dumps(_WrittenBy064(d)))
    assert type(restored) is pycedar.dict
    assert dict(restored.items()) == {'key': 1}
    # What 0.6.4 can read. (0.6.4 が読める形)
    assert d.__reduce__() == (pycedar._dict_from_image, (str, d.dumps()))


def test_copy_independent_from_original():
    import copy

    trie = pycedar.dict()
    trie['apple'] = 1

    for shallow_or_deep in (copy.copy, copy.deepcopy):
        clone = shallow_or_deep(trie)
        assert clone['apple'] == 1
        clone['apple'] = 9
        assert trie['apple'] == 1


def test_stub_covers_public_api():
    """The stub must keep up with the runtime API.
    (スタブが実装の公開APIから取り残されないことを保証する)"""
    import re
    from pathlib import Path

    stub_path = Path(__file__).resolve().parent.parent / 'pycedar-stubs' / '__init__.pyi'
    if not stub_path.is_file():
        # Not available when running against an installed wheel without stubs.
        pytest.skip('pycedar-stubs is not available in this checkout')

    stub = stub_path.read_text(encoding='utf-8')
    blocks = _split_stub_blocks(stub)

    # Curated module-level names; the module namespace also leaks import
    # artifacts (sys, PackageNotFoundError) that are not API.
    # (モジュールレベルの名前。モジュール名前空間には import の副産物が
    #  露出しているが API ではない)
    for name in ('dict', 'base_trie', 'str_trie', 'bytes_trie', 'unicode_trie', 'node'):
        assert name in blocks, 'class %s is missing from the stub' % name
    assert '__version__: str' in stub, '__version__ is missing from the stub'

    # Names that are readable at runtime but are deliberately not documented
    # API, so the stub leaves them out.
    # (実行時には読めるが文書化済みAPIではないため、スタブから意図的に除外)
    skips = {
        # implementation detail exposed by Cython's readonly declaration
        # (Cython の readonly 宣言により露出している内部実装)
        ('dict', 'fallback_cast'),
    }
    documented_dunders = {
        'dict': {'__len__', '__contains__', '__iter__', '__getitem__',
                 '__setitem__', '__delitem__', '__repr__', '__reduce__'},
        'base_trie': {'__reduce__'},
        'str_trie': {'__reduce__'},
        'bytes_trie': '__reduce__',
        'unicode_trie': {'__reduce__'},
        'node': {'__repr__', '__str__'},
    }
    documented_dunders['bytes_trie'] = {'__reduce__'}

    for cls_name, cls in (
        ('dict', pycedar.dict),
        ('base_trie', pycedar.base_trie),
        ('str_trie', pycedar.str_trie),
        ('bytes_trie', pycedar.bytes_trie),
        ('unicode_trie', pycedar.unicode_trie),
        ('node', pycedar.node),
    ):
        expected = {name for name in dir(cls) if not name.startswith('_')}
        expected |= {d for d in documented_dunders.get(cls_name, set()) if hasattr(cls, d)}
        expected -= {name for cls_key, name in skips if cls_key == cls_name}
        # Subclasses inherit from base_trie; members declared only on the base
        # class's stub block count as covered.
        # (サブクラスは base_trie を継承する。基底クラスのブロックに宣言が
        #  あるメンバはカバー扱いにする)
        search_text = blocks.get(cls_name, '')
        if cls_name in ('str_trie', 'bytes_trie', 'unicode_trie'):
            search_text += blocks.get('base_trie', '')
        missing = sorted(
            name for name in expected
            if not re.search(r'\b%s\b\s*[:=(]' % re.escape(name), search_text)
        )
        assert not missing, (
            'the stub does not cover %s of pycedar.%s; update pycedar-stubs/__init__.pyi'
            % (missing, cls_name)
        )


def _split_stub_blocks(stub_text):
    """Split the stub into {class name: block text}. (スタブをクラスごとのブロックに分割する)"""
    import re
    parts = re.split(r'(?m)^class (\w+)', stub_text)
    return {parts[i]: parts[i + 1] for i in range(1, len(parts), 2)}


def test_concurrent_tries_are_independent():
    """Smoke test for free-threaded builds: concurrent workers, each on its own
    trie, must not interfere. Under the GIL this only passes trivially; on a
    free-threaded interpreter it exercises real parallelism.
    (フリースレッド版向けスモークテスト。別々のトライを並行操作しても互いに
     干渉しないこと。GIL 版では自明に通るが、フリースレッド版では実並行を
     行使する)"""
    import threading

    def worker(index, results):
        d = pycedar.dict()
        for i in range(500):
            key = 'k%d' % ((i + index) % 250)
            d[key] = i
            # reads must observe the writes made on this same trie
            # (同一トライへの書き込みが読み出しから観測できること)
            if d.get(key) != i:
                results.append((index, 'read mismatch', key))
                return
            if i % 50 == 0:
                d.pop(key)
                if key in d:
                    results.append((index, 'pop failed', key))
                    return
        results.append((index, None, None))

    # d[key] stores a C int; values above 255 exercise real int storage
    d = pycedar.dict()
    d['probe'] = 257
    assert d['probe'] == 257

    results = []
    threads = [threading.Thread(target=worker, args=(i, results)) for i in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    failures = [(i, reason) for i, reason, _ in results if reason is not None]
    assert not failures, failures


def _random_words(count, alphabet, max_len, seed=42):
    import random

    rng = random.Random(seed)
    return [
        ''.join(rng.choice(alphabet) for _ in range(rng.randint(1, max_len)))
        for _ in range(count)
    ]


def test_icommon_prefix_matches_list_versions():
    """The lazy variants must return exactly what the list versions return:
    same triples in the same order, over str and bytes keys, for several
    prefixes, max_size values and a non-root from_id.
    (遅延版は list 版と同じ要素を同じ順で返すこと。str/bytes 両方で複数の
     プレフィックス、max_size、非ルートの from_id について検証する)"""
    cases = (
        (pycedar.str_trie, _random_words(300, 'abcdef', 6), ['', 'a', 'ab', 'abcdef', 'zzz', '']),
        (pycedar.bytes_trie, [w.encode() for w in _random_words(300, 'abcdef', 6)],
         [b'', b'a', b'ab', b'abcdef', b'zzz']),
    )
    for trie_cls, words, probes in cases:
        trie = trie_cls()
        for i, word in enumerate(words):
            trie.set(word, i)
        for probe in probes:
            assert trie.common_prefix_search(probe) == list(trie.icommon_prefix_search(probe))
            assert trie.common_prefix_predict(probe) == list(trie.icommon_prefix_predict(probe))
        # max_size caps both variants identically; 0 yields nothing.
        # (max_size の上限は両者で同じ。0 は何も返さない)
        for max_size in (0, 1, 3, 10, -1):
            assert list(trie.icommon_prefix_search(probes[1], 0, max_size)) == \
                trie.common_prefix_search(probes[1], 0, max_size)
            assert list(trie.icommon_prefix_predict(probes[1], 0, max_size)) == \
                trie.common_prefix_predict(probes[1], 0, max_size)
        # A subtree root scopes predict the same way in both versions.
        # (部分木の根を from_id に渡した場合も両版で同じ)
        _, subtree, _ = trie.traverse(probes[1])
        assert trie.common_prefix_predict(probes[-1], subtree) == \
            list(trie.icommon_prefix_predict(probes[-1], subtree))


def test_icommon_prefix_generators_are_lazy():
    """The i-prefixed queries return iterators, not lists.
    (i 付きクエリは list ではなくイテレータを返すこと)"""
    trie = pycedar.str_trie()
    trie.set('apple', 1)
    for gen in (trie.icommon_prefix_search('apple'), trie.icommon_prefix_predict('a')):
        assert iter(gen) is gen
        assert list(gen)  # iterable one item at a time (1件ずつ反復できる)


def test_icommon_prefix_generators_hold_their_key():
    """The key is borrowed for the whole iteration: a generator built on a
    temporary key string (referenced by nothing but the generator frame) must
    survive explicit GC passes between the yields and still produce exactly
    what the list version produces. This would crash or corrupt if the
    implementation ever borrowed the key buffer without keeping the key
    object alive.
    (キーは反復全体で借用される: ジェネレータのフレーム以外から参照されていない
     一時的なキー文字列でジェネレータを作り、yield の合間に明示的に GC を回して
     も完走し、list 版と同じ結果になること。実装が key オブジェクトを生かした
     まま借用バッファを使わなくなったら壊れるはずの検査)"""
    import gc

    for trie_cls in (pycedar.str_trie, pycedar.bytes_trie):
        trie = trie_cls()
        cast = (lambda s: s.encode('utf-8')) if trie_cls is pycedar.bytes_trie \
            else (lambda s: s)
        for i in range(100):
            trie.set(cast('g%03d' % i), i)

        # The probe factory builds a fresh temporary on every call: once it is
        # passed into the generator call, nothing but the generator frame
        # references it, so the frame must be the one keeping the borrowed
        # buffer valid across these gc.collect() calls.
        # (probe 工場は呼び出しごとに一時オブジェクトを作る。ジェネレータに渡した
        #  後はフレームしか参照しておらず、gc.collect() を挟んでも借用バッファが
        #  有効であり続けることが求められる)
        mk = (lambda: b''.join([b'g', b'0'])) if trie_cls is pycedar.bytes_trie \
            else (lambda: ''.join(['g', '0']))
        # Bound cdef methods are recreated on each attribute access, so the
        # lazy/eager pairs are listed explicitly rather than compared by
        # identity.
        # (Cython のバウンドメソッドはアクセスのたびに新規オブジェクトになるため、
        #  遅延/即時の組は同一性比較ではなく明示的に対応させる)
        for lazy, eager in (
            (trie.icommon_prefix_search, trie.common_prefix_search),
            (trie.icommon_prefix_predict, trie.common_prefix_predict),
        ):
            gen = lazy(mk())
            out = []
            for step, item in enumerate(gen):
                # An explicit GC pass between yields; every 10th item is
                # enough to exercise reuse of a freed key.
                # (yield の合間に明示的な GC を回す。10件に1回で十分)
                if step % 10 == 0:
                    gc.collect()
                out.append(item)
            assert out == eager(mk())

        # Partial iteration then dropping the generator leaves the trie valid.
        # (途中でジェネレータを放棄してもトライは健全なまま)
        gen = trie.icommon_prefix_predict(cast('g'))
        next(gen)
        del gen
        gc.collect()
        assert trie.num_keys() == 100
        assert list(trie.icommon_prefix_predict(cast('g'))) == \
            trie.common_prefix_predict(cast('g'))


def test_loads_accepts_bytes_like_and_rejects_others():
    """loads() takes any bytes-like image and keeps its contents when the
    image is rejected; non-buffer types raise TypeError.
    (loads() は bytes 類のイメージを受け付け、不正なイメージは中身を保持した
     まま拒否する。バッファ以外は TypeError)"""
    d = pycedar.dict()
    d['x'] = 7
    image = d.dumps()

    for data in (bytearray(image), memoryview(bytearray(image))):
        fresh = pycedar.dict()
        assert fresh.loads(data) == 0
        assert fresh['x'] == 7

    # An empty image is malformed by definition. (空のイメージは定義上不正)
    fresh = pycedar.dict()
    assert fresh.loads(b'') == -1
    assert fresh.loads(bytearray()) == -1

    # A malformed image is rejected without touching the contents.
    # (不正なイメージは中身を触らずに拒否される)
    fresh['x'] = 7
    assert fresh.loads(bytearray(b'bad')) == -1
    assert fresh['x'] == 7

    with pytest.raises(TypeError):
        fresh.loads('not a buffer')


def test_dict_repr_is_capped_and_dict_like():
    """repr shows at most _REPR_MAX_ITEMS pairs in sorted-key order, marks the
    cut with '...', and keeps bytes keys distinguishable.
    (repr はソート順に上限件数まで表示し、それ以上は '...' で省略する。
     bytes のキーも見分けがつくこと)"""
    d = pycedar.dict()
    assert repr(d) == 'pycedar.dict({})'

    d['apple'] = 1
    assert repr(d) == "pycedar.dict({'apple': 1})"

    d = pycedar.dict()
    for i in range(12):
        d['k%02d' % i] = i
    text = repr(d)
    assert text.count(': ') == 8, text
    assert text.startswith("pycedar.dict({'k00': 0, ")
    assert text.endswith(', ...})'), text
    assert "'k08'" not in text

    b = pycedar.dict(bytes)
    b[b'bb'] = 3
    assert repr(b) == "pycedar.dict({b'bb': 3})"


### memory safety (メモリ安全性)

def test_one_byte_keys_do_not_alias_or_corrupt_shared_constants():
    """cedar used to write into CPython's shared one-byte ``bytes`` constant.

    (CPython が共有する1バイトの bytes 定数に cedar が書き込んでいた)

    Every one-byte key came back as the last one enumerated, and ``b'\\0'``
    changed for the whole process.
    (1バイトのキーがすべて最後に列挙したキーに化け、プロセス全体の b'\\0' も変わった)
    """
    raw = pycedar.dict(bytes)
    text = pycedar.dict()
    for index, name in enumerate('abc'):
        raw[name.encode()] = index
        text[name] = index

    assert list(raw) == [b'a', b'b', b'c']
    assert list(text) == ['a', 'b', 'c']
    # Built at runtime, so that it is the shared constant and not a literal.
    # (リテラルではなく共有定数そのものを得るため実行時に作る)
    assert bytes([0])[0] == 0


@pytest.mark.parametrize('value', [0, 5, 10 ** 9, -10 ** 9])
def test_looking_up_a_key_containing_a_nul_byte_is_a_plain_miss(value):
    """Such a query used to read a stored value as an array index and crash.

    (格納値を配列の添字として読み、セグメンテーション違反になっていた)
    """
    d = pycedar.dict()
    for key in ('a', 'ab', 'ac', 'long tail'):
        d[key] = value

    for query in ('\x00', 'a\x00', 'a\x00b', 'long tail\x00', 'long tail\x00\x00\x00\x00\x00z'):
        assert query not in d
        assert d.get(query) == pycedar.base_trie.NO_VALUE
        assert d.get_node(query) is None
        assert list(d.find(query)) == []
        assert d.pop(query, None) is None
        with pytest.raises(KeyError):
            del d[query]
    assert len(d) == 4


@pytest.mark.parametrize('read_first', [False, True])
def test_deleting_right_after_load(tmp_path, read_first):
    """Deleting before any write used to crash after ``load()``.

    (``load()`` の後、書き込みより先に削除すると落ちていた)
    """
    source = {'key %d' % index: index for index in range(300)}
    d = pycedar.dict()
    for key, value in source.items():
        d[key] = value
    path = tmp_path / 'erase.dat'
    assert d.save(path) == 0

    loaded = pycedar.dict()
    assert loaded.load(path) == 0
    if read_first:
        # Enumerating restores only part of the bookkeeping. (走査は一部だけを復元する)
        assert len(list(loaded)) == len(source)
    for key in list(source)[::2]:
        del loaded[key]
        del source[key]
    loaded['added'] = source['added'] = 1
    assert dict(loaded.items()) == source


class _Index:
    """An integer-like type, as those of NumPy. (NumPy の整数のような型)"""

    def __init__(self, value):
        self.value = value

    def __index__(self):
        return self.value


class _NumpyBool:
    """NumPy's bool: no __index__, but __int__ and a dtype of kind 'b'.

    (NumPy の bool と同じく、__index__ が無く、__int__ と種別 'b' の dtype を持つ)
    """

    class dtype:
        kind = 'b'

    def __bool__(self):
        return True

    def __int__(self):
        return 1


@pytest.mark.parametrize('value', [1.5, 3.0, float('nan'), Decimal('1.5'),
                                   Fraction(3, 2), '1', None])
def test_values_that_are_not_integers_are_rejected(value):
    """Floats used to be truncated without a word. (黙って切り捨てられていた)"""
    d = pycedar.dict()
    d['key'] = 7
    for write in (d.__setitem__, d.set, d.setdefault, d.update,
                  d.trie.set, d.trie.update):
        for key in ('key', 'new'):
            with pytest.raises(TypeError, match='must be an integer, not'):
                write(key, value)
    for trie in (pycedar.bytes_trie(), pycedar.unicode_trie()):
        key = b'key' if isinstance(trie, pycedar.bytes_trie) else 'key'
        for write in (trie.set, trie.update):
            with pytest.raises(TypeError, match='must be an integer, not'):
                write(key, value)
        assert trie.num_keys() == 0
    assert dict(d.items()) == {'key': 7}


@pytest.mark.parametrize('value, expected', [
    (True, 1), (False, 0), (_Index(5), 5), (_NumpyBool(), 1),
])
def test_integer_like_values_are_accepted(value, expected):
    d = pycedar.dict()
    d['item'] = value
    d.set('set', value)
    d.setdefault('default', value)
    d.update('update', value)
    assert dict(d.items()) == dict.fromkeys(['default', 'item', 'set', 'update'], expected)
    with pytest.raises(OverflowError):
        d['item'] = _Index(2 ** 31)
    with pytest.raises(ValueError):
        d['item'] = _Index(-1)
    assert d['item'] == expected


def test_update_reports_overflow_and_keeps_the_value():
    d = pycedar.dict()
    for start, delta in ((2 ** 31 - 1, 1), (2 ** 31 - 1, 2 ** 31 - 1),
                         (-2 ** 31, -1), (-2 ** 31, -2 ** 31), (2 ** 30, 2 ** 30)):
        d['counter'] = start
        with pytest.raises(OverflowError):
            d.update('counter', delta)
        assert d['counter'] == start

    # The extremes themselves are reachable. (両端の値そのものには到達できる)
    d['counter'] = 2 ** 31 - 2
    assert d.update('counter', 1) == 2 ** 31 - 1
    d['counter'] = -2 ** 31 + 1
    assert d.update('counter', -1) == -2 ** 31


### changes during iteration (走査中の変更)

def _numbered(count=300):
    d = pycedar.dict()
    for index in range(count):
        d['key %d' % index] = index
    return d


@pytest.mark.parametrize('change', [
    lambda d, key: d.__setitem__(key + ' new', 1),
    lambda d, key: d.update(key + ' new'),
    lambda d, key: d.__delitem__(key),
    lambda d, key: d.popitem(),
    lambda d, key: d.clear(),
    lambda d, key: d.trie.clear(False),
    lambda d, key: d.loads(pycedar.dict().dumps()),
], ids=['insert', 'update-insert', 'delete', 'popitem', 'clear', 'clear-no-reuse', 'loads'])
@pytest.mark.parametrize('iterate', [
    iter,
    lambda d: d.items(),
    lambda d: d.nodes(),
    lambda d: d.find('key'),
    lambda d: d.trie.icommon_prefix_predict('key'),
], ids=['iter', 'items', 'nodes', 'find', 'predict'])
def test_changing_the_keys_while_iterating_raises(iterate, change):
    """Some of these used to crash, others ended the loop early in silence.

    (落ちるか、黙って途中で終わるかのどちらかだった)
    """
    d = _numbered()
    iterator = iterate(d)
    next(iterator)
    change(d, 'key 0')
    with pytest.raises(RuntimeError):
        next(iterator)


def test_changing_the_keys_during_a_lazy_search_raises():
    t = pycedar.str_trie()
    for index, key in enumerate(('a', 'ab', 'abc')):
        t.set(key, index)
    iterator = t.icommon_prefix_search('abc')
    assert next(iterator)[0] == 'a'
    t.erase('abc')
    with pytest.raises(RuntimeError):
        next(iterator)


def test_overwriting_values_while_iterating_is_allowed():
    """As with the builtin dict. (組み込みの dict と同じ)"""
    d = _numbered()
    for key in d:
        d[key] += 1000
    assert sorted(d.values()) == [index + 1000 for index in range(300)]


def test_serializing_while_iterating_does_not_disturb_the_walk(tmp_path):
    d = _numbered()
    for index in range(0, 300, 3):
        del d['key %d' % index]
    expected = list(d.items())

    walked = []
    for item in d.items():
        walked.append(item)
        assert d.save(tmp_path / 'walk.dat') == 0
        restored = pycedar.dict()
        assert restored.loads(d.dumps()) == 0
        assert list(restored.items()) == expected
    assert walked == expected


def test_an_abandoned_iterator_does_not_block_later_changes():
    d = _numbered()
    next(d.items())
    iterator = iter(d)
    next(iterator)
    iterator.close()
    # Once no generator is active, shrinking is back in effect.
    # (走査中のジェネレータが無くなれば shrink も再び効く)
    for index in range(100, 300):
        del d['key %d' % index]
    unshrunk = len(d.dumps(shrink=False))
    assert len(d.dumps()) < unshrunk
    assert len(list(d)) == 100


### file paths (ファイルパス)

def test_save_and_load_accept_path_objects(tmp_path):
    d = _numbered(3)
    path = tmp_path / 'path.dat'
    assert d.save(path) == 0
    restored = pycedar.dict()
    assert restored.load(path) == 0
    assert list(restored.items()) == list(d.items())

    raw = pycedar.str_trie()
    assert raw.open(path) == 0
    assert raw.save(tmp_path / 'raw.dat') == 0


def test_a_path_containing_a_nul_byte_is_rejected(tmp_path, monkeypatch):
    """It used to be cut short, writing a file under another name.

    (途中で切れ、別名のファイルに書き込んでいた)
    """
    monkeypatch.chdir(tmp_path)
    d = _numbered(1)
    with pytest.raises(ValueError):
        d.save('cut\x00short.dat')
    with pytest.raises(ValueError):
        d.load('cut\x00short.dat')
    with pytest.raises(TypeError):
        d.save(3)
    assert list(tmp_path.iterdir()) == []


@pytest.mark.skipif(not os.path.exists('/dev/full'), reason='needs /dev/full')
@pytest.mark.parametrize('count', [3, 3000])
def test_save_reports_a_full_disk(count):
    """It used to return 0 with the data lost. (データを失っても 0 を返していた)"""
    assert _numbered(count).save('/dev/full') == -1


### replacing the file on save (保存時のファイルの置き換え)

posix_only = pytest.mark.skipif(os.name != 'posix', reason='needs POSIX')


def _load(path):
    d = pycedar.dict()
    assert d.load(path) == 0
    return dict(d.items())


@posix_only
@pytest.mark.parametrize('existing', [True, False])
def test_a_failed_save_keeps_the_previous_file(tmp_path, existing):
    """It used to leave the beginning of the new image in its place.

    (以前は、書きかけの新しいデータに置き換わっていた)
    """
    path = tmp_path / 'kept.dat'
    if existing:
        assert _numbered(3).save(path) == 0
    # A limit on the file size stops the writing halfway, like a full disk.
    # Set in another process, since it cannot always be raised again.
    # (ファイルの大きさの上限で、ディスクの空き不足と同じく途中で書き込みを
    #  失敗させる。元に戻せないことがあるため、別のプロセスで設定する)
    code = """
import resource, signal, sys, pycedar
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
d = pycedar.dict()
for i in range(3000):
    d['key %d' % i] = i
resource.setrlimit(resource.RLIMIT_FSIZE, (8192, 8192))
print(d.save(sys.argv[1]))
"""
    output = subprocess.check_output([sys.executable, '-c', code, str(path)])
    assert output.strip() == b'-1'
    if existing:
        assert _load(path) == dict(_numbered(3).items())
        assert list(tmp_path.iterdir()) == [path]
    else:
        assert list(tmp_path.iterdir()) == []


def test_save_replaces_the_file_and_leaves_nothing_else(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    for name in ('relative.dat', str(tmp_path / 'absolute.dat')):
        for count in (3000, 3):
            d = _numbered(count)
            assert d.save(name) == 0
            assert _load(name) == dict(d.items())
    assert sorted(os.listdir(tmp_path)) == ['absolute.dat', 'relative.dat']


@posix_only
def test_save_keeps_the_permissions_and_follows_the_umask(tmp_path):
    path = tmp_path / 'mode.dat'
    old = os.umask(0o027)
    try:
        assert _numbered(3).save(path) == 0
        assert path.stat().st_mode & 0o777 == 0o640
        path.chmod(0o604)
        os.utime(path, (1, 1))
        assert _numbered(4).save(path) == 0
    finally:
        os.umask(old)
    assert path.stat().st_mode & 0o777 == 0o604
    assert path.stat().st_mtime > 1


@posix_only
def test_save_through_a_symbolic_link_keeps_the_link(tmp_path):
    (tmp_path / 'data').mkdir()
    target = tmp_path / 'data' / 'target.dat'
    link = tmp_path / 'link.dat'
    link.symlink_to(os.path.join('data', 'target.dat'))
    # The first save creates the target of a dangling link.
    # (最初の保存では、リンク先がまだ無い)
    for count in (3, 5):
        assert _numbered(count).save(link) == 0
        assert link.is_symlink()
        assert _load(target) == dict(_numbered(count).items())
    assert list((tmp_path / 'data').iterdir()) == [target]


@posix_only
def test_save_writes_directly_to_a_file_with_hard_links(tmp_path):
    path = tmp_path / 'one.dat'
    assert _numbered(3).save(path) == 0
    os.link(path, tmp_path / 'two.dat')
    assert _numbered(5).save(path) == 0
    assert _load(tmp_path / 'two.dat') == dict(_numbered(5).items())


@posix_only
@pytest.mark.skipif(hasattr(os, 'geteuid') and os.geteuid() == 0,
                    reason='root ignores the permissions')
def test_save_respects_a_read_only_file_and_directory(tmp_path):
    path = tmp_path / 'file.dat'
    assert _numbered(3).save(path) == 0
    # A replacement would not need the permission to write to the file.
    # (置き換えだけなら、ファイルの書き込み権限が無くてもできてしまう)
    path.chmod(0o444)
    assert _numbered(5).save(path) == -1
    assert _load(path) == dict(_numbered(3).items())
    # No temporary file can be created here, but the file can be written.
    # (一時ファイルは作れないが、ファイルには書ける)
    path.chmod(0o644)
    tmp_path.chmod(0o555)
    try:
        assert _numbered(5).save(path) == 0
    finally:
        tmp_path.chmod(0o755)
    assert _load(path) == dict(_numbered(5).items())


def test_save_falls_back_when_the_file_cannot_be_replaced(tmp_path, monkeypatch):
    """As on Windows, while another program has the file open.

    (Windows で、ほかのプログラムがファイルを開いているときなど)
    """
    path = tmp_path / 'busy.dat'
    assert _numbered(3).save(path) == 0

    def refuse(source, target):
        raise PermissionError(errno.EACCES, 'in use')

    monkeypatch.setattr(os, 'replace', refuse)
    assert _numbered(5).save(path) == 0
    assert _load(path) == dict(_numbered(5).items())
    assert list(tmp_path.iterdir()) == [path]


def test_save_while_the_file_is_open_for_reading(tmp_path):
    path = tmp_path / 'open.dat'
    assert _numbered(3).save(path) == 0
    with open(path, 'rb'):
        assert _numbered(5).save(path) == 0
    assert _load(path) == dict(_numbered(5).items())
    assert list(tmp_path.iterdir()) == [path]


def test_save_in_append_mode_still_appends(tmp_path):
    path = tmp_path / 'two.dat'
    first, second = _numbered(3), _numbered(5)
    assert first.save(path) == 0
    offset = path.stat().st_size
    assert second.save(path, 'ab') == 0
    raw = pycedar.str_trie()
    assert raw.open(path, 'rb', offset) == 0
    assert raw.num_keys() == 5
    assert path.read_bytes() == first.dumps() + second.dumps()


def test_dict_can_be_subscripted_in_annotations():
    assert pycedar.dict[str].__origin__ is pycedar.dict
    assert pycedar.base_trie[bytes].__args__ == (bytes,)


### deleting after a round trip (復元後の削除)

@pytest.mark.parametrize('kind', ['load', 'loads'])
def test_deleting_after_a_round_trip_keeps_the_root_intact(tmp_path, kind):
    """The root used to be put at the head of the list of empty nodes.

    (復元時に根が空きノードの先頭として登録され、削除で上書きされていた)
    """
    def round_trip(d):
        if kind == 'loads':
            return pickle.loads(pickle.dumps(d))
        path = tmp_path / 'round.dat'
        assert d.save(path) == 0
        restored = pycedar.dict(bytes)
        assert restored.load(path) == 0
        return restored

    # The smallest sequence that corrupted the trie. (壊れる最小の手順)
    d = round_trip(pycedar.dict(bytes))
    d[b'\x01\x08\x07'] = 7
    d[b'\x08\x08'] = 7
    del d[b'\x08\x08']
    assert dict(d.items()) == {b'\x01\x08\x07': 7}

    randomizer = random.Random(20261223)
    for _ in range(20):
        d, expected = pycedar.dict(bytes), {}
        for step in range(200):
            key = bytes(randomizer.choices(b'\x01\x02\x03ab\xff', k=randomizer.randint(1, 6)))
            if randomizer.random() < 0.6:
                d[key] = expected[key] = step
            else:
                assert d.pop(key, None) == expected.pop(key, None)
            if step % 40 == 39:
                d = round_trip(d)
        assert dict(d.items()) == expected


def test_deleting_when_every_first_byte_is_in_use():
    d = pycedar.dict(bytes)
    expected = {}
    for first in range(1, 256):
        for rest in (b'', b'x'):
            d[bytes([first]) + rest] = expected[bytes([first]) + rest] = first
    for first in (5, 77, 200):
        for rest in (b'', b'x'):
            del d[bytes([first]) + rest], expected[bytes([first]) + rest]
        d[bytes([first]) + b'y'] = expected[bytes([first]) + b'y'] = 9
    assert dict(d.items()) == expected
