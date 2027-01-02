# pycedar

[![version](https://img.shields.io/pypi/v/pycedar.svg)](https://pypi.org/project/pycedar/)
[![python](https://img.shields.io/pypi/pyversions/pycedar.svg)](https://pypi.org/project/pycedar/)
[![tests](https://github.com/akivajp/pycedar/actions/workflows/tests.yml/badge.svg?branch=master)](https://github.com/akivajp/pycedar/actions/workflows/tests.yml)
[![license](https://img.shields.io/pypi/l/pycedar.svg)](#ライセンス)

効率よく更新できるダブル配列トライ ``cedar`` を、Cython で Python から使えるようにした
バインディングです。文字列から整数への対応表を ``dict`` のように省メモリで扱え、
接頭辞検索もできます。

The English README is available at [README.md](README.md).

``cedar`` の公式サイト: http://www.tkl.iis.u-tokyo.ac.jp/~ynaga/cedar/

## 動作環境

* Python 3.9 以降
* 64bit プラットフォーム（Windows または POSIX 互換の Linux/macOS）
* ソースからビルドする場合は C++ コンパイラ（wheel では不要）

Linux、macOS、Windows 上の CPython 3.9 〜 3.15 で動作を検証しています。3.14 と
3.15 のフリースレッド版（``3.14t``、``3.15t``）も対象です。wheel は Linux (x86_64,
aarch64)、macOS (x86_64, arm64)、Windows (AMD64, ARM64) 向けに提供しています。
フリースレッド対応を宣言しているため、import しても GIL は有効になりません。
複数のスレッドから**別々の**トライを同時に使えます（[制約事項](#制約事項) 参照）。

## なぜダブル配列トライを使うのか

トライはキーを配列の中に埋め込んで保持するため、キーごとの文字列オブジェクトが
要りません。また、ハッシュマップではできない接頭辞検索ができます。

4〜16 文字のランダムな小文字キー 200000 件を整数に対応付けた場合の実測値
（`benchmarks/bench.py`、CPython 3.13、Linux x86_64）:

| | 組み込み `dict` | pycedar |
| --- | ---: | ---: |
| ハッシュテーブルと値 | 13.43 MB | — |
| キー文字列 | 9.73 MB | — |
| ノード配列 | — | 2.35 MB |
| tail 配列 | — | 2.06 MB |
| **合計** | **23.16 MB** | **4.40 MB** |
| 1キーあたり | 121 バイト | 23 バイト |

その代わり、**1 件ずつの検索には `dict` のおよそ 2 倍の時間がかかります**（同じ
データで 30 ns 対 16 ns。数値は環境によって変わります）。キーが多くてメモリ使用量が
問題になる場合や、接頭辞検索が必要な場合は pycedar が向いています。1 件ずつの検索
しか使わないなら `dict` で十分です。

手元の環境で計測する方法は `python benchmarks/bench.py --help` で確認できます。

## インストール

### PyPI のリリース版からインストールする

```shell
$ pip install pycedar
```

### GitHub の master からインストールする

```shell
$ pip install https://github.com/akivajp/pycedar/archive/master.zip
```

## 型検査

型スタブは ``pycedar-stubs`` パッケージ (PEP 561) として同梱されています。
pycedar をインストールすれば型検査器や IDE が自動で API を認識するため、
追加の設定は不要です。型注釈には ``pycedar.dict[str]`` や ``pycedar.dict[bytes]`` の
ようにキーの型を書けます。

## 使い方

### dict のように使う

```python
>>> import pycedar

>>> d = pycedar.dict()
>>> len(d)
0
>>> bool(d)
False
>>> list(d)
[]

>>> d['nineteen'] = 19
>>> d.set('twenty', 20)
20
>>> d['twenty one'] = 21
>>> d['twenty two'] = 22
>>> d['twenty three'] = 23
>>> d['twenty four'] = 24

>>> len(d)
6
>>> bool(d)
True
>>> list(d)
['nineteen', 'twenty', 'twenty four', 'twenty one', 'twenty three', 'twenty two']
>>> list(d.keys())
['nineteen', 'twenty', 'twenty four', 'twenty one', 'twenty three', 'twenty two']
>>> list(d.values())
[19, 20, 24, 21, 23, 22]
>>> list(d.items())
[('nineteen', 19), ('twenty', 20), ('twenty four', 24), ('twenty one', 21), ('twenty three', 23), ('twenty two', 22)]
>>> d['twenty four']
24
>>> 'twenty four' in d
True
>>> del d['twenty four']
>>> 'twenty four' in d
False
>>> d['twenty four']
Traceback (most recent call last):
    ...
KeyError: 'twenty four'
>>> d.get('twenty three')
23
>>> d.get('twenty four')       # 既定値は base_trie.NO_VALUE
-1
>>> d.get('twenty four', None) is None
True
```

接頭辞検索はジェネレータを返します。

```python
>>> list(d.find(''))
[('nineteen', 19), ('twenty', 20), ('twenty one', 21), ('twenty three', 23), ('twenty two', 22)]
>>> list(d.find('tw'))
[('twenty', 20), ('twenty one', 21), ('twenty three', 23), ('twenty two', 22)]
>>> list(d.find('twenty t'))
[('twenty three', 23), ('twenty two', 22)]
>>> list(d.find_keys('twenty'))
['twenty', 'twenty one', 'twenty three', 'twenty two']
>>> list(d.find_values('twenty'))
[20, 21, 23, 22]
```

ノードはトライの中の位置を表し、そこを起点に続きを検索できます。

```python
>>> n = d.get_node('twenty')
>>> n.key()
'twenty'
>>> n.value()
20
>>> [child.key() for child in n.find_nodes(' t')]
[' three', ' two']

>>> d.get_node('twenty ') is None    # 経路はあるが値を持たない
True
```

ファイルへの保存と読み込みもできます。

```python
>>> d.save('test.dat')
0
>>> d2 = pycedar.dict()
>>> d2.setdefault('eighteen', 18)
18
>>> list(d2.items())
[('eighteen', 18)]
>>> d2.load('test.dat')              # 中身を丸ごと置き換える
0
>>> list(d2.items())
[('nineteen', 19), ('twenty', 20), ('twenty one', 21), ('twenty three', 23), ('twenty two', 22)]
>>> d2.setdefault('eighteen', 18)
18
>>> list(d2.items())
[('eighteen', 18), ('nineteen', 19), ('twenty', 20), ('twenty one', 21), ('twenty three', 23), ('twenty two', 22)]
```

ファイルを使わず ``bytes`` に書き出すこともできます。pickle とコピーにも対応しています。

```python
>>> import pickle, copy

>>> image = d.dumps()
>>> restored = pickle.loads(pickle.dumps(d))
>>> restored['twenty']
20
>>> clone = copy.deepcopy(d)             # copy.copy も同様に動く
>>> clone['twenty'] = 999
>>> d['twenty']
20

>>> d.pop('twenty two')                  # dict.pop と同様
22
>>> d.pop('twenty two', 'gone')
'gone'
>>> d.popitem()                          # ソート順で最初のキーを取り除く
('nineteen', 19)
```

#### 組み込みの ``dict`` との違い

* キーは挿入順ではなくソート順（バイト順）に並びます。そのため ``popitem()`` は、
  最後に入れたキーではなく最小のキーを取り除きます。
* ``get()`` で既定値を省略すると、キーが無いときに ``None`` ではなく ``-1``
  （``base_trie.NO_VALUE``）を返します。
* ``update(key, delta)`` は 1 つのキーの値に加算するメソッドで、別の辞書を
  取り込むものではありません。
* ``keys()``、``values()``、``items()`` はビューではなく、一度だけ使えるジェネレータを返します。
* 値は C の ``int`` に限られ、使えないキーと値があります（[制約事項](#制約事項) 参照）。
* ``==`` は同じオブジェクトかどうかだけを調べます。中身を比べるときは、
  ``dict(d1) == dict(d2)`` のように変換してから比べてください。
* 作成時に渡せるのはキーの型だけです。辞書やキーワード引数で中身を渡すことは
  できないので、作成した後に 1 件ずつ代入してください。

``dict`` と同じく、反復中にキーを追加・削除すると ``RuntimeError`` になります。
既にあるキーの値を書き換えるのは問題ありません。

### bytes をキーにする

``pycedar.dict`` には作成時にキーの型を指定します。違う型のキーを渡すと ``TypeError`` に
なります。

```python
>>> b = pycedar.dict(bytes)
>>> b[b'cedar'] = 1
>>> b[b'cedarpp'] = 2
>>> list(b.items())
[(b'cedar', 1), (b'cedarpp', 2)]
>>> b['str key'] = 3
Traceback (most recent call last):
    ...
TypeError: Argument 'key' has incorrect type (expected bytes, got str)
```

``str`` のキーは UTF-8 に変換してから cedar に渡します。そのため、低水準 API が返す
長さは文字数ではなく**バイト数**です。

### トライのクラスを直接使う

``pycedar.dict`` はトライクラスの薄いラッパーです。cedar 本来の動作が必要な場合は、
トライクラスを直接使えます。

```python
>>> t = pycedar.str_trie()
>>> t.set('apple', 1)
1
>>> t.set('applet', 2)
2
>>> t.set('apply', 3)
3

>>> t.exact_match_search('apple')      # (値, 長さ, ノードID)
(1, 5, 259)
>>> t.exact_match_search('app')[0]     # キーの途中までなので値が無い
-1

>>> t.common_prefix_search('applet')   # 'applet' の接頭辞になっているキー
[('apple', 1, 259), ('applet', 2, 368)]
>>> [key for key, value, node_id in t.common_prefix_predict('app')]
['le', 'let', 'ly']

>>> t.erase('apply')
0
>>> t.erase('apply')                   # 削除済み
-1
>>> t.num_keys()
2
```

2 種類の接頭辞検索の違いに注意してください。

* ``common_prefix_search(key)`` は、登録済みのキーのうち ``key`` の**接頭辞になっている
  もの**を返します。キーは全体が返ります。
* ``common_prefix_predict(key)`` は、``key`` で始まる登録済みのキーを探し、``key`` より
  **後ろの部分だけ**を返します。

どちらにも、結果をリストにまとめず 1 件ずつ返す遅延版があります。一致するキーが
非常に多い場合や、先頭の数件だけ欲しい場合に使います。

```python
>>> [key for key, value, node_id in t.icommon_prefix_predict('app')]   # 'apply' は上で削除済み
['le', 'let']
>>> list(t.icommon_prefix_search('applet'))
[('apple', 1, 259), ('applet', 2, 368)]
```

遅延版は、リスト版と同じ結果を同じ順で返します。反復中にキーを追加・削除すると
``RuntimeError`` になります。速くなるかどうかは、どこで打ち切るかで決まります。
``benchmarks/bench.py`` の既定の 20000 キーで計測したところ、2 文字の
``common_prefix_predict`` で先頭の 1 件だけを取り出す時間は、全件をリストにする場合の
約 1/10 でした（接頭辞 1 つあたり 332 ns 対 2892 ns）。最後まで取り出すと、リスト版より
約 1 割遅くなります。``common_prefix_search`` の結果はキー 1 バイトにつき最大 1 件なので、
どちらを使っても時間はかかりません。

トライ全体や部分木を列挙するには ``begin`` / ``next`` を使います。

```python
>>> result, from_id, pos = t.traverse('app')   # 部分木の位置を求める
>>> value, node_id, length = t.begin(from_id, pos)
>>> while value != pycedar.base_trie.NO_PATH:
...     print(t.suffix(node_id, length), value)
...     value, node_id, length = t.next(node_id, length, from_id)
apple 1
applet 2
```

## API リファレンス

### ``pycedar.base_trie``

全トライクラスの基底クラスです。直接インスタンス化することは想定していません。

| メンバー | 説明 |
| --- | --- |
| ``NO_VALUE`` | ``-1``。ノードはあるが値が無いときに返る。 |
| ``NO_PATH`` | ``-2``。該当する経路が無いときに返る。列挙の終わりも表す。 |
| ``root`` | トライの根を指す ``node`` オブジェクト。 |
| ``clear(reuse=True)`` | すべてのキーを削除する。 |
| ``capacity()``, ``size()``, ``length()``, ``total_size()``, ``unit_size()``, ``nonzero_size()``, ``nonzero_length()``, ``num_keys()`` | cedar の内部統計。``num_keys()`` は登録済みキー数。 |
| ``begin(from_id=0, length=0)`` | 列挙を開始する。``(値, ノードID, 長さ)`` を返す。 |
| ``next(node_id, length, root=0)`` | 列挙を進める。``(値, ノードID, 長さ)`` を返す。 |
| ``open(filepath, mode='rb', offset=0, size=0)`` | 保存したトライを読み込む。成功で ``0``、失敗で ``-1`` を返す。 |
| ``save(filepath, mode='wb', shrink=True)`` | トライをファイルに保存する。成功で ``0``、失敗で ``-1`` を返す。 |
| ``dumps(shrink=True)`` | トライを ``bytes`` に書き出して返す。``save()`` のファイルとバイト単位で同じ形式なので、相互に読み込める。 |
| ``loads(data)`` | ``dumps()`` や ``save()`` のデータで中身を置き換える。``bytes``、``bytearray``、``memoryview`` などを渡せる。``0`` / ``-1`` を返す。形式が不正なら、元の中身を残したまま ``-1`` を返す。 |
| ``icommon_prefix_search(key, from_id=0, max_size=-1)`` | ``common_prefix_search()`` の遅延版。同じ ``(キー, 値, ノードID)`` を 1 件ずつ返すジェネレータ。下記の各クラスで使える。 |
| ``icommon_prefix_predict(key, from_id=0, max_size=-1)`` | ``common_prefix_predict()`` の遅延版。同じ ``(接尾辞, 値, ノードID)`` を 1 件ずつ返すジェネレータ。下記の各クラスで使える。 |

### ``pycedar.str_trie`` / ``pycedar.bytes_trie`` / ``pycedar.unicode_trie``

``base_trie`` の派生クラスで、キーの型がそれぞれ ``str``、``bytes``、``unicode`` です。
Python 3 では ``unicode`` は ``str`` と同じなので、``unicode_trie`` の動作は ``str_trie`` と
変わりません。後方互換のために残しています。

``base_trie`` のメンバーに加えて、次のメソッドがあります。

| メソッド | 説明 |
| --- | --- |
| ``set(key, value)`` | ``key`` に ``value`` を設定する。設定した値を返す。空のキーは ``KeyError``。 |
| ``update(key, delta=0)`` | ``key`` の値に ``delta`` を足し、新しい値を返す。未登録なら ``0`` に足して登録する。結果が C の ``int`` に収まらなければ ``OverflowError``。 |
| ``erase(key, from_id=0)`` | ``key`` を削除する。削除したら ``0``、未登録なら ``-1`` を返す。 |
| ``exact_match_search(key, from_id=0)`` | ``(値, 長さ, ノードID)`` を返す。見つからなければ、値は ``NO_VALUE`` か ``NO_PATH`` になる。 |
| ``common_prefix_search(key, from_id=0, max_size=-1)`` | ``key`` の接頭辞になっているキーを、``(キー, 値, ノードID)`` のリストで返す。 |
| ``common_prefix_predict(key, from_id=0, max_size=-1)`` | ``key`` で始まるキーを、``(接尾辞, 値, ノードID)`` のリストで返す。接尾辞は ``key`` より後ろの部分。 |
| ``traverse(key, from_id=0, pos=0)`` | ``from_id`` から、``key`` の ``pos`` バイト目以降を順にたどる。``(値, ノードID, 位置)`` を返す。 |
| ``suffix(node_id, length=0)`` | ``node_id`` で終わるキーの、末尾 ``length`` バイトを返す。 |

``max_size`` は返す件数の上限で、``-1`` なら無制限です。``from_id`` を指定すると、
検索範囲をその部分木に絞れます。

### ``pycedar.node``

トライの中の位置を表すオブジェクトです。``base_trie.root``、``dict.root``、
``dict.get_node()``、``dict.nodes()``、``node.find_nodes()`` から取得できます。

| メンバー | 説明 |
| --- | --- |
| ``id``, ``length``, ``root`` | 位置の情報（読み取り専用）。 |
| ``key()`` | このノードが表すキー（``root`` からの相対）。 |
| ``value()`` | このノードの値。 |
| ``track()`` | ``(id, length, root)`` を返す。 |
| ``traverse(key)`` | ``key`` 以下の部分木をたどり、``(値, ノードID, 長さ)`` を順に返すジェネレータ。 |
| ``find_nodes(key)`` | ``key`` 以下の部分木をたどり、``node`` を順に返すジェネレータ。 |
| ``get_node(key)`` | ``key`` の ``node``。キーが無いか、値が無ければ ``None``。 |

### ``pycedar.dict``

トライを ``dict`` のように使うためのクラスです。``pycedar.dict(key_type)`` には
``str``（既定）か ``bytes`` を渡します。

| メンバー | 説明 |
| --- | --- |
| ``trie``, ``root``, ``type`` | 内部のトライ、その根の ``node``、キーの型。 |
| ``d[key]`` | 値を返す。キーが無ければ ``KeyError``。 |
| ``d[key] = value`` | 値を設定する。空のキーは ``KeyError``。 |
| ``del d[key]`` | キーを削除する。無ければ ``KeyError``。 |
| ``key in d``, ``len(d)``, ``iter(d)`` | キーの有無、キーの数、キーの反復。 |
| ``get(key, default=NO_VALUE)`` | 値を返す。キーが無ければ ``default`` を返す。 |
| ``set(key, value)`` | 値を設定し、その値を返す。 |
| ``setdefault(key, value=0)`` | キーが無いときだけ設定する。設定後の値を返す。 |
| ``pop(key, default=…)`` | キーを取り除いて値を返す。キーが無ければ ``default`` を返し、省略時は ``KeyError``。 |
| ``popitem()`` | ソート順で最初の ``(キー, 値)`` を取り除いて返す。空なら ``KeyError``。 |
| ``update(key, delta=0)`` | キーの値に ``delta`` を足す。キーが無ければ ``0`` に足して登録する。 |
| ``clear()`` | すべてのキーを削除する。 |
| ``keys()``, ``values()``, ``items()``, ``nodes()`` | トライ全体をたどるジェネレータ。 |
| ``find(prefix)``, ``find_keys(prefix)``, ``find_values(prefix)`` | ``prefix`` で始まるキーだけをたどるジェネレータ。 |
| ``get_node(key)`` | ``key`` の ``node``。無ければ ``None``。 |
| ``save(filepath, mode='wb', shrink=True)`` | トライをファイルに保存する。``0`` / ``-1`` を返す。 |
| ``load(filepath, mode='rb')`` | 保存したトライで中身を置き換える。``0`` / ``-1`` を返す。 |
| ``dumps(shrink=True)`` | トライを ``bytes`` に書き出して返す。``save()`` のファイルと同じ形式。 |
| ``loads(data)`` | ``dumps()`` や ``save()`` のデータで中身を置き換える。``bytes``、``bytearray``、``memoryview`` などを渡せる。``0`` / ``-1`` を返す。 |

``pycedar.dict`` とトライクラスは ``pickle``、``copy.copy()``、``copy.deepcopy()`` に対応して
います。内部では ``dumps()`` と同じ形式を使います。サブクラスの型と属性も復元します。
属性は pickle できるものに限ります。``pycedar.dict`` のサブクラスの ``__init__`` は、
復元のときには呼ばれません。0.6.4 までは、サブクラスも属性の無い ``pycedar.dict`` として
復元されていました。その動作に戻すには、次のように書きます。

```python
>>> class Bare(pycedar.dict):
...     def __reduce__(self):
...         plain = pycedar.dict(self.type)
...         plain.loads(self.dumps())
...         return plain.__reduce__()
>>> type(copy.copy(Bare())) is pycedar.dict
True
```

``filepath`` には ``str`` のほか、``pathlib.Path`` などのパスオブジェクトを渡せます。

``pycedar.__version__`` でインストール済みパッケージのバージョンを取得できます。

## 制約事項

### 1 つのトライを複数のスレッドから同時に操作できない

フリースレッド（PEP 703）への対応を宣言しており、フリースレッド版の CPython 3.14 /
3.15 で動作します。**別々の**トライを複数のスレッドから同時に使うことは可能で、
テストでも検証しています。

ただし、個々のトライはスレッドセーフではありません。フリースレッド版で**同じ**トライを
同時に操作すると、中身が壊れたりインタプリタが落ちたりします。トライを共有する場合は
ロックで保護してください。GIL がある場合、1 回のメソッド呼び出しの途中で割り込まれる
ことはありませんが、複数の呼び出しをまとめて扱うにはやはりロックが必要です。

### トライを変更すると、取得済みのノードは使えなくなる

``node`` オブジェクトや低水準 API のノード ID は、cedar の配列の中の位置です。キーの追加と
削除、``clear()``、``load()``、``loads()`` を行うと、位置が変わったり無効になったりします。
``save()``、``dumps()``、pickle 化、コピーも配列を詰め直すため同様です（``save()`` と
``dumps()`` は ``shrink=False`` を渡せば詰め直しません）。使われていない ID を渡すと
``ValueError`` になりますが、古い ID が別のキーに再利用されている場合は区別できず、
誤った結果が返ります。これらの操作をした後は、ノードを取得し直してください。

### 値は C の ``int`` に限られ、``-1`` と ``-2`` は使えない

値は C の ``int`` として保存するため、``-2**31`` 以上 ``2**31-1`` 以下の整数に限られます。
範囲外の値は ``OverflowError`` になります。``update()`` の結果が範囲を外れる場合も同じで、
元の値は変わりません。

渡せるのは整数だけです。``int`` と ``bool`` のほか、NumPy の整数など ``__index__`` を持つ
型も使えます。``float`` や ``Decimal`` は、小数部が無くても ``TypeError`` になります。
0.6.4 までは、エラーを出さずに小数部を切り捨てていました。切り捨ててよい場合は、
``int()`` で変換してから渡してください。

```python
>>> rounded = pycedar.dict()
>>> rounded['key'] = 1.5
Traceback (most recent call last):
    ...
TypeError: the value must be an integer, not float; ...
>>> rounded['key'] = int(1.5)
>>> rounded['key']
1
```

``-1`` と ``-2`` は、cedar が「値なし」（``base_trie.NO_VALUE``）と「経路なし」
（``base_trie.NO_PATH``）を表すために使っています。どの方法でも登録できません。

```python
>>> limited = pycedar.dict()
>>> limited['key'] = -1
Traceback (most recent call last):
    ...
ValueError: -1 is reserved and cannot be stored: ...
```

``update()`` では、加える値ではなく**加算した結果**を検査します。結果が ``-1`` か ``-2`` に
なる場合は加算を取り消すので、元の値は変わりません。（``update()`` で新しく作られた
キーの場合は、値 ``0`` で登録されたまま残ります。）

```python
>>> limited['counter'] = 1
>>> limited.update('counter', -3)     # 1 + (-3) == -2
Traceback (most recent call last):
    ...
ValueError: -2 is reserved and cannot be stored: ...
>>> limited['counter']
1
```

これ以外の値は、負の数も含めてそのまま保存され、読み出せます。

0.3.0 より前はこの 2 つも登録でき、エラーを出さずにトライが壊れていました。``-1`` を
登録したキーは、反復では現れるのに ``in``、``get()``、``d[key]`` では見つかりません。
``-2`` を登録すると反復がそこで終わり、以降のキーがすべて見えなくなります。古い版で
どちらかを登録していた場合、その値は当時から正しく読み出せていません。

### キーに NUL バイトを含められない

cedar はキーの末尾部分を NUL 終端の文字列として配列に保存します。キー自体に NUL が
含まれるとこの配列が壊れるため、登録を拒否します。

```python
>>> keyed = pycedar.dict()
>>> keyed['a\x00b'] = 1
Traceback (most recent call last):
    ...
ValueError: key contains a NUL byte, ...
```

検索に使うのは問題ありません。単に見つからないだけです。

0.4.0 より前は登録できていました。その後で接頭辞が同じキーを登録すると、メモリが
壊れてインタプリタごと落ちていました。

### 保存形式は環境に依存し、破損や改ざんを完全には検出できない

cedar の ``.dat`` 形式は、書き出したマシンのポインタ幅とバイトオーダーに依存します。
チェックサムも持ちません。途中で切れたファイルや、参照先が範囲を外れたファイルは
``-1`` を返して拒否しますが、値や文字だけの破損は検出できません。同じ種類の環境で
pycedar が書き出した、信頼できるファイルだけを読み込んでください。

``dumps()`` / ``loads()`` と ``pickle`` も同じ形式を使うため、同じ制約があります。

### 入出力の失敗は戻り値で通知される

``save()`` / ``load()`` / ``open()`` は、失敗しても例外を送出しません。成功で ``0``、失敗で
``-1`` を返すので、必ず戻り値を確認してください。

ただしメモリ不足の場合は、``save()`` も ``load()`` も ``MemoryError`` を送出します。
``load()`` がメモリ不足で失敗すると、元の中身を先に解放しているため**トライは空に
なります**。オブジェクト自体はそのまま使い続けられます。詳細は
[``pycedar/core/cedar/README.md``](pycedar/core/cedar/README.md) を参照してください。

### ``save()`` はファイルを置き換える

``save()`` は、同じディレクトリの一時ファイルに書き出してから、元のファイルと
置き換えます。ディスクの空き不足などで失敗しても、途中でプロセスが強制終了しても、
前のファイルは残ります。保存中にほかのプログラムが読み込んだ場合は、前の内容が
読めます。そのため、次の点に注意してください。

- 前のファイルと新しいファイルの両方が入る空き容量が必要です。
- すでにファイルを開いているプログラムからは、前の内容が見え続けます。
- プロセスが強制終了すると、``.pycedar-*.tmp`` というファイルが残ることがあります。

シンボリックリンク、所有者、権限は保ちます（Linux では ACL も保ちます。Windows では、
新しいファイルのアクセス権はディレクトリのものになります）。次の場合は従来どおり直接
書き込むので、失敗すると書きかけのファイルが残ることがあります。

- ``mode`` が ``'ab'`` のように、ファイルを最初から書き直すものではない
- 通常のファイルではない、またはほかにハードリンクがある
- 置き換えられない。たとえば、ディレクトリに書き込み権限が無い場合や、Windows で
  ほかのプログラムがファイルを開いている場合、パスに ASCII 以外の文字を含む場合

ディスクへの書き出しの完了までは待たないため、停電の場合はデータを失うことがあります。
常に直接書き込みたい場合は、``dumps()`` を使ってください。

```python
>>> with open('test.dat', 'wb') as file:
...     size = file.write(d.dumps())
```

## 開発

```shell
$ python -m pip install --upgrade pip
$ python -m pip install . pytest
$ pytest
```

``pycedar.pyx`` を編集しながら、その場でビルドし直す場合は次のようにします。

```shell
$ python -m pip install "Cython>=3.1,<4" setuptools
$ python setup.py build_ext --inplace
```

``./clean.sh`` でビルド生成物を削除できます。

### ベンチマーク

``benchmarks/bench.py`` は主な操作の実行時間を計測します。変更の効果を見るには、
変更前と変更後のビルドでそれぞれ実行して比べてください。

```shell
$ python benchmarks/bench.py --label before
$ python benchmarks/bench.py --label after
```

``rich`` が入っていれば表形式で、無ければプレーンテキストで出力します。
指定できる項目は ``--help`` を参照してください。

## リリース手順

バージョンは [``pycedar/VERSION``](pycedar/VERSION) の 1 箇所のみで管理します。

1. ``pycedar/VERSION`` と ``CHANGELOG.md`` を更新する。
2. コミットして ``master`` に push する。
3. 対応するタグを push する（例: ``git tag v0.2.0 && git push origin v0.2.0``）。

[リリースワークフロー](.github/workflows/release.yml) がタグと
``pycedar/VERSION`` の一致を検証し、sdist と、Linux・macOS・Windows 向けの wheel
（``cibuildwheel`` を使用）をビルドします。その後、Trusted Publishing で PyPI に公開し、
GitHub のリリースを作成します。

## ライセンス

pycedar は ``cedar`` 本体と同じ条件で配布しています。GPLv2、LGPLv2.1、BSD-2-Clause の
いずれかを選べます。ライセンス文書は
[``pycedar/core/cedar/``](pycedar/core/cedar/) 以下に同梱しています。

## クレジット

``cedar`` の作者は Naoki Yoshinaga 氏です。``pycedar/core/cedar/`` に同梱しているコピーには、
pycedar 側で変更を加えています。変更内容とその理由、2022 年版の tarball を取り込まなかった
理由、新しい版に更新するときに適用し直す変更は、
[``pycedar/core/cedar/README.md``](pycedar/core/cedar/README.md) にまとめています。

各リリースの貢献者は [CHANGELOG.md](CHANGELOG.md) を参照してください。
