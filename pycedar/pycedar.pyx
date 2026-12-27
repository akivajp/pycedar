# distutils: language=c++
# -*- coding: utf-8 -*-

"""
Python binding of cedar (implementation of efficiently-updatable double-array trie) using Cython
"""

# system library
import errno as _errno
import os as _os
import stat as _stat
import sys
from binascii import hexlify as _hexlify
from os import fsencode as _fsencode
from shutil import copystat as _copystat
from types import GenericAlias as _GenericAlias
import copyreg as _copyreg

# stl classes
from libc.stdlib cimport free
from libc.string cimport memchr
from libcpp.vector cimport vector

# local libraries
from pycedar cimport da
from pycedar cimport npos_t

### package version
# pycedar/VERSION is the single source of truth; setup.py reads it and bakes it
# into the distribution metadata, which is read back here at runtime so that the
# version never has to be maintained in two places.
# (版情報の単一の情報源は pycedar/VERSION。実行時は配布メタデータから読み戻す)
try:
    from importlib.metadata import PackageNotFoundError
    from importlib.metadata import version as _get_distribution_version
    try:
        __version__ = _get_distribution_version('pycedar')
    except PackageNotFoundError:
        # Built in place without being installed. (未インストールのin-placeビルド)
        __version__ = 'unknown'
except ImportError:  # pragma: no cover
    __version__ = 'unknown'

### CPython C-API
# Used to hand cedar a key's bytes without allocating a copy of them.
# (キーのバイト列をコピーせずに cedar へ渡すために使う)
cdef extern from "Python.h":
    bint PyUnicode_Check(object o)
    const char* PyUnicode_AsUTF8AndSize(object o, Py_ssize_t* size) except NULL
    bint PyBytes_Check(object o)
    char* PyBytes_AS_STRING(object o)
    Py_ssize_t PyBytes_GET_SIZE(object o)
    object PyBytes_FromStringAndSize(const char* v, Py_ssize_t len)
    object PyNumber_Index(object o)
    int PyBytes_AsStringAndSize(object o, char** buf, Py_ssize_t* length) except -1

cdef extern from "limits.h":
    int INT_MIN
    int INT_MAX

### sentinel values
# C level mirrors of base_trie.NO_VALUE / NO_PATH. The class attributes stay as
# the public API; these are what the hot paths compare against, so that a lookup
# does not have to build a Python tuple of Python ints on every call.
# (公開APIはクラス属性のまま。内部の高頻度経路はこのC定数と比較する)
cdef int _NO_VALUE = -1
cdef int _NO_PATH  = -2

### sentinel for dict.pop()'s omitted default
# A distinct object, so that pop(key) (raise on missing) and pop(key, default)
# can be told apart even when the caller passes None or a falsy default.
# (pop(key) と pop(key, default) を区別するための専用オブジェクト。
#  呼び出し側が None や偽値を渡しても判別できる)
_POP_MISSING = object()

### cap on the pairs shown by dict.__repr__
# A trie can hold millions of keys; showing all of them would produce an
# unusable string. The repr shows at most this many pairs, then '...'.
# (トライは大量のキーを格納しうるため、repr で全件を出すと文字列が使い物に
#  ならなくなる。上限件数を超えた分は '...' で省略する)
cdef Py_ssize_t _REPR_MAX_ITEMS = 8

### compatible converters (bytes <-> {str,unicode})

cdef bytes py2_str_to_bytes(str s):
    # as-is
    return bytes(s)
cdef bytes py3_str_to_bytes(str s):
    return bytes(s, 'utf-8')

cdef bytes py2_unicode_to_bytes(unicode u):
    return u.encode('utf-8')
cdef bytes py3_unicode_to_bytes(unicode u):
    return bytes(u, 'utf-8')

cdef str py2_bytes_to_str(bytes b):
    # as-is
    return str(b)
cdef str py3_bytes_to_str(bytes b):
    return b.decode('utf-8')

cdef unicode py2_bytes_to_unicode(bytes b):
    return b.decode('utf-8')
cdef unicode py3_bytes_to_unicode(bytes b):
    return b.decode('utf-8')

cdef bytes   (*str_to_bytes)(str)
cdef bytes   (*unicode_to_bytes)(unicode)
cdef str     (*bytes_to_str)(bytes)
cdef unicode (*bytes_to_unicode)(bytes)

if sys.version_info.major >= 3:
    str_to_bytes     = py3_str_to_bytes
    unicode_to_bytes = py3_unicode_to_bytes
    bytes_to_str     = py3_bytes_to_str
    bytes_to_unicode = py3_bytes_to_unicode
else:
    str_to_bytes     = py2_str_to_bytes
    unicode_to_bytes = py2_unicode_to_bytes
    bytes_to_str     = py2_bytes_to_str
    bytes_to_unicode = py2_bytes_to_unicode

cdef str to_str(object s):
    if isinstance(s, str):
        return s
    elif isinstance(s, bytes):
        return bytes_to_str(s)
    elif isinstance(s, unicode):
        # should be python2.x
        return s.encode('utf-8')
    else:
        raise TypeError("expected str, bytes or unicode, but given: %s" % type(s).__name__)

cdef bytes to_bytes(object s):
    if isinstance(s, bytes):
        return s
    elif isinstance(s, unicode):
        return unicode_to_bytes(s)
    else:
        raise TypeError("expected str, bytes or unicode, but given: %s" % type(s).__name__)

cdef unicode to_unicode(object s):
    if isinstance(s, unicode):
        return s
    elif isinstance(s, bytes):
        return bytes_to_unicode(s)
    else:
        raise TypeError("expected str, bytes or unicode, but given: %s" % type(s).__name__)


cdef int value_to_int(object value) except? -1:
    """Convert a value or delta to a C int without losing a fraction.
    (値や差分を、小数部を黙って捨てずに C の int に変換する)

    A C ``int`` argument would call ``__int__``, which truncates floats. Only
    integers and types with ``__index__`` are accepted. NumPy's bool is handled
    apart, because its ``__index__`` is deprecated or missing, depending on the
    version.
    (引数を C の int で受けると __int__ が呼ばれ、浮動小数点数が切り捨てられる。
     整数と __index__ を持つ型だけを受け付ける。NumPy の bool は、版によって
     __index__ が非推奨または存在しないため、別に扱う)
    """
    if isinstance(value, int):
        return value
    if getattr(getattr(value, 'dtype', None), 'kind', None) == 'b':
        return int(value)
    if not hasattr(value, '__index__'):
        raise TypeError(
            "the value must be an integer, not %s; convert it with int() "
            "to drop the fraction" % type(value).__name__)
    return PyNumber_Index(value)


cdef bytes path_to_bytes(object filepath):
    """Encode a path (str or os.PathLike) for cedar's fopen().
    (str または os.PathLike のパスを cedar の fopen() 向けに変換する)

    A NUL would silently cut the name short, so it is refused, as the builtin
    ``open()`` does.
    (NUL があると別名のファイルを黙って開くため、組み込みの open() と同様に拒否する)
    """
    cdef bytes encoded = _fsencode(filepath)
    if b'\0' in encoded:
        raise ValueError("embedded null byte in the file path")
    return encoded


### saving through a temporary file
# Only the modes that rewrite the file from scratch can go through a temporary
# one. Appending ('ab'), updating in place ('r+b') and the exclusive creation of
# some C libraries ('wbx') depend on the file itself.
# (一時ファイルを経由できるのは、ファイルを最初から書き直すモードだけ。追記・
#  その場での更新・一部の C ライブラリの排他的な作成は、対象のファイル自体に依存する)
_REWRITING_MODES = ('w', 'wb', 'w+', 'wb+', 'w+b')

# After these errors, writing to the file directly would only lose its contents.
# After any other one, such as a read-only directory, a bind mounted file, or a
# file that another program has open on Windows, it may still work.
# (このエラーの後に直接書いても、元の中身を失うだけになる。それ以外は、直接なら
#  書ける場合がある。書き込めないディレクトリ、バインドマウントされたファイル、
#  Windows でほかのプログラムが開いているファイルなど)
_STORAGE_ERRORS = (_errno.ENOSPC, _errno.EDQUOT, _errno.EIO)


def _replaceable_target(bytes path, str mode):
    """Return ``(target, status)`` when ``path`` can be saved by replacing it.

    ``target`` is ``path`` with symbolic links resolved, so that a link keeps
    pointing to the file it names, and ``status`` is the ``stat`` result, or
    ``None`` for a new file. Returns ``None`` when the file has to be written
    directly.
    (置き換えで保存できるなら (対象, stat の結果) を返す。リンクを保つため、対象は
     リンクを辿った先。新しいファイルなら stat は None。直接書くしかなければ
     None を返す)
    """
    cdef bytes target = path
    if mode not in _REWRITING_MODES:
        return None
    if _os.path.islink(path):
        target = _os.path.realpath(path)
    if sys.platform == 'win32' and not target.isascii():
        # fopen() reads the name in the ANSI code page there, so the os module
        # would look at another file.
        # (fopen() は名前を ANSI コードページとして読むため、os モジュールが見る
        #  ファイルと食い違う)
        return None
    try:
        status = _os.stat(path)
    except FileNotFoundError:
        return target, None
    if not _stat.S_ISREG(status.st_mode) or status.st_nlink > 1:
        # A device or a pipe, or a file with other hard links, which would keep
        # the old contents.
        # (デバイスやパイプ。またはハードリンクがあり、置き換えると別の名前の側に
        #  古い中身が残るファイル)
        return None
    if target != path and not _os.path.samestat(status, _os.stat(target)):
        # /proc/self/fd/N of a deleted file, for example. (削除済みのファイルなど)
        return None
    # Replacing needs no write permission on the file itself, so a read-only
    # file has to be noticed here.
    # (置き換えにはファイル自体の書き込み権限が不要なため、読み取り専用の
    #  ファイルにはここで気づく必要がある)
    _os.close(_os.open(target, _os.O_WRONLY))
    return target, status


def _create_beside(bytes target, status):
    """Create an empty file next to ``target`` with its owner and permissions.

    (対象と同じディレクトリに、所有者と権限をそろえた空のファイルを作る)
    """
    # The name does not contain that of the target, which may already be as long
    # as the file system allows.
    # (対象の名前は長さの上限に達していることがあるため、含めない)
    cdef bytes temporary = _os.path.join(
        _os.path.dirname(target),
        b'.pycedar-' + _hexlify(_os.urandom(8)) + b'.tmp')
    # 0o666 is what fopen() uses; the umask applies to both.
    # (fopen() と同じ 0o666。どちらにも umask が効く)
    _os.close(_os.open(temporary, _os.O_WRONLY | _os.O_CREAT | _os.O_EXCL, 0o666))
    if status is not None:
        try:
            if hasattr(_os, 'chown'):
                created = _os.stat(temporary)
                if (created.st_uid, created.st_gid) != (status.st_uid, status.st_gid):
                    _os.chown(temporary, status.st_uid, status.st_gid)
            # Includes the extended attributes, which hold ACLs on Linux. The
            # times are set again by the writing that follows.
            # (Linux の ACL を持つ拡張属性も写す。時刻は、続く書き込みで更新される)
            _copystat(target, temporary)
        except BaseException:
            _os.unlink(temporary)
            raise
    return temporary


cdef class base_trie:
    """
    base trie class
    please use specialized classes below
    """
    cdef da[int] obj
    # Bumped whenever the node layout changes, so that a running generator can
    # notice that its position is no longer valid.
    # (ノード配置が変わるたびに増やす。実行中のジェネレータが位置の失効を検出する)
    cdef size_t _version
    # Number of generators currently walking this trie. (走査中のジェネレータ数)
    cdef Py_ssize_t _iterators
    NO_VALUE = -1
    NO_PATH  = -2

    def __cinit__(self):
        self.obj

    @property
    def root(self):
        """The ``node`` object for the trie root. (トライの根を指す node)

        Built on demand: a stored one would refer back to the trie, and the
        arrays of a dropped trie would stay allocated until the garbage
        collector happens to run.
        (都度作る。保持するとトライとの循環参照になり、不要になったトライの配列が、
         GC が動くまで解放されない)
        """
        return node(self, 0, 0)

    cpdef void clear(self, bool reuse=True):
        # cedar leaves null arrays behind without ``reuse``, and any later call
        # would crash. The arrays are released either way.
        # (reuse 無しだと配列が NULL のまま残り、以後の呼び出しで落ちる。
        #  配列の解放はどちらでも行われる)
        self._version += 1
        self.obj.clear(True)

    cpdef size_t capacity(self):
        return self.obj.capacity()
    cpdef size_t size(self):
        return self.obj.size()
    cpdef size_t length(self):
        return self.obj.length()
    cpdef size_t total_size(self):
        return self.obj.total_size()
    cpdef size_t unit_size(self):
        return self.obj.unit_size()
    cpdef size_t nonzero_size(self):
        return self.obj.nonzero_size()
    cpdef size_t nonzero_length(self):
        return self.obj.nonzero_length()
    cpdef size_t num_keys(self):
        return self.obj.num_keys()

    cpdef (int,npos_t,size_t) begin(self, npos_t from_id=0, size_t length=0):
        check_position(self, from_id)
        cdef int result = self.obj.begin(from_id, length)
        return result, from_id, length

    cpdef (int,npos_t,size_t) next(self, npos_t from_id, size_t length, npos_t root=0):
        check_position(self, from_id)
        cdef int result = self.obj.next(from_id, length, root)
        return result, from_id, length

    @classmethod
    def __class_getitem__(cls, item):
        """Allow ``base_trie[str]`` in annotations. (型注釈での添字表記を許す)"""
        return _GenericAlias(cls, item)

    cpdef int open(self, object filepath, str mode = 'rb', size_t offset = 0, size_t size = 0):
        cdef bytes path = path_to_bytes(filepath)
        self._version += 1
        return self.obj.open(path, str_to_bytes(mode), offset, size)

    cpdef int save(self, object filepath, str mode = 'wb', bool shrink = True):
        """Write the trie image to a file. (トライをファイルに保存する)

        Returns ``0`` on success and ``-1`` on failure. The image is written to
        a temporary file in the same directory, which then replaces
        ``filepath``, so a failure keeps the previous file. The file is written
        directly, as before, where a replacement would change more than its
        contents or is not possible; see the README.
        (成功で 0、失敗で -1 を返す。同じディレクトリの一時ファイルに書いてから
         置き換えるので、失敗しても前のファイルが残る。置き換えると中身以外も
         変わる場合や、置き換えられない場合は直接書く。詳細は README を参照)
        """
        cdef bytes path = path_to_bytes(filepath)
        cdef bytes c_mode = str_to_bytes(mode)
        cdef bytes temporary
        cdef bool may_shrink = self._may_shrink(shrink)
        try:
            found = _replaceable_target(path, mode)
            if found is None:
                return self.obj.save(path, c_mode, may_shrink)
            target, status = found
            temporary = _create_beside(target, status)
        except OSError as e:
            if e.errno in _STORAGE_ERRORS:
                return -1
            return self.obj.save(path, c_mode, may_shrink)
        try:
            if self.obj.save(temporary, c_mode, may_shrink) != 0:
                return -1
            try:
                _os.replace(temporary, target)
            except OSError as e:
                if e.errno in _STORAGE_ERRORS:
                    return -1
                return self.obj.save(path, c_mode, may_shrink)
            temporary = None
            return 0
        finally:
            if temporary is not None:
                try:
                    _os.unlink(temporary)
                except OSError:
                    pass

    cdef bool _may_shrink(self, bool shrink):
        """Skip the shrinking while a generator is walking the trie.

        Shrinking rewrites the tail array in place and would invalidate the
        generator's position. It only affects the size of the image.
        (shrink は tail 配列を書き換え、走査中の位置を失効させるため見送る。
         影響するのはイメージの大きさだけ)
        """
        return shrink and self._iterators == 0

    cpdef bytes dumps(self, bool shrink=True):
        """Serialize the trie image into bytes. (トライイメージを bytes に直列化する)

        The layout is byte-for-byte what ``save()`` writes to a file, so
        ``dumps()`` output can be written to a file and read back with
        ``open()``/``load()``. The image stays platform-dependent (pointer size
        and byte order) exactly like the file format, and carries no
        checksum. A malformed image is reported by ``loads()`` returning ``-1``;
        allocation failures raise ``MemoryError``.
        (save() がファイルに書き出すのと同一レイアウトのため、dumps() の結果を
         ファイルに書いて open()/load() で読み戻せる。プラットフォーム依存や
         改竄検査の無さもファイル形式と同じ。不正な入力は loads() が -1 を返す。
         確保失敗は MemoryError)
        """
        cdef char* buf = NULL
        cdef size_t length = 0
        # cedarpp.h allocates the image and hands ownership to us.
        # (cedarpp.h 側で確保し、所有権を受け取る)
        self.obj.save(&buf, &length, self._may_shrink(shrink))
        try:
            return PyBytes_FromStringAndSize(buf, <Py_ssize_t>length)
        finally:
            # The bytes object copies the contents, so the buffer can go now.
            # (bytes オブジェクトが中身をコピーするため、バッファは直後に解放してよい)
            free(buf)

    cpdef int loads(self, object data):
        """Replace the trie with a serialized image. (直列化イメージで中身を置き換える)

        Accepts any bytes-like object holding the image produced by
        ``dumps()`` (or ``save()``) — ``bytes``, ``bytearray``, a
        ``memoryview``, and other one-dimensional C-contiguous buffers.
        Returns ``0`` on success and ``-1`` for malformed input, matching the
        ``save()`` / ``load()`` convention. Unlike ``load()``, a malformed
        image is rejected before the current contents are touched, so the
        trie keeps them and stays reusable. The same holds when copying the
        image runs out of memory (raised as ``MemoryError``).
        The caller's buffer is copied, so it may be released right after the
        call.
        (dumps() または save() が生成したイメージを格納した bytes 類を受け取る。
         bytes, bytearray, memoryview 等の1次元 C 連続バッファを受け付ける。
         save()/load() の慣習に合わせ、成功時 0、不正入力時 -1 を返す。load() と
         異なり、不正なイメージは現在の中身に触れる前に拒否されるため中身は
         保持される。イメージを写すときの確保失敗 (MemoryError) でも同じ。
         バッファはコピーされるため、呼び出し後すぐ解放してよい)
        """
        cdef const unsigned char[::1] view = data
        if view.shape[0] == 0:
            # The image always carries the tail-length prefix, so an empty
            # buffer is malformed by definition; report it without taking the
            # address of a zero-length view.
            # (イメージは必ず tail 長のプレフィックスを持つため、空バッファは
            #  定義上不正。長さ0のビューのアドレスは取らない)
            return -1
        self._version += 1
        return self.obj.open(<const char*>(&view[0]), <size_t>view.shape[0])

    def __reduce__(self):
        # Pickle through the serialized image, passing the class explicitly so
        # that the specialized subclasses round trip as themselves.
        # (直列化イメージ経由で pickle 化する。特殊化クラスがそのまま復元されるよう
        #  クラスオブジェクトを明示的に渡す)
        return _with_state(self, _trie_from_image, (self.__class__, self.dumps()))

    ### lazy variants of the prefix queries (前方一致クエリの遅延版)
    # Implemented once here and inherited by every specialization; the key
    # conversion dispatches on the trie's key type. Generators must be plain
    # def (Cython does not allow cpdef generators).
    # (ここに一度だけ実装し各特殊化クラスが継承する。キー型の検査はトライに
    #  応じて行われる。ジェネレータは cpdef にできないため def)

    def icommon_prefix_search(self, object key, npos_t from_id=0, int max_size=-1):
        """Lazily yield ``(key, value, node_id)`` for every stored key that is
        a prefix of ``key``, in increasing length order.

        Same results in the same order as
        ``common_prefix_search()``, produced one at a time so that no list is
        materialized; iterate it or convert with ``list()``. Adding or removing
        keys while iterating raises ``RuntimeError``.
        (key の前置キーを短い順に ``(key, value, node_id)`` で遅延生成する。
         common_prefix_search() と同じ結果を同じ順で1件ずつ生成する。
         list に変換するかそのまま反復する。反復中にキーを増減させると
         RuntimeError になる)
        """
        return _iter_common_prefix_search(self, key, from_id, max_size)

    def icommon_prefix_predict(self, object key, npos_t from_id=0, int max_size=-1):
        """Lazily yield ``(suffix, value, node_id)`` for every stored key that
        starts with ``key``, in sorted-key order.

        The key field is the part of each matching key *below* ``key`` — the
        same relative suffix the list version returns. Same results in the
        same order as ``common_prefix_predict()``, produced one at a time;
        iterate it or convert with ``list()``. Adding or removing keys while
        iterating raises ``RuntimeError``.
        (key で始まるキーをソート順に ``(suffix, value, node_id)`` で遅延生成する。
         key フィールドは list 版と同じく、プレフィックス key より下の部分のみ。
         common_prefix_predict() と同じ結果を同じ順で1件ずつ生成する。
         反復中にキーを増減させると RuntimeError になる)
        """
        return _iter_common_prefix_predict(self, key, from_id, max_size)

    ### type dependent operations (型に依存する操作)
    # Declared here purely so that calls dispatch through the vtable. The shared
    # helpers below and pycedar.dict only ever hold a base_trie reference, and
    # without these declarations every call became a method lookup by name, with
    # each C integer argument boxed into a Python int on the way in.
    # (共通ヘルパーと pycedar.dict は base_trie 型しか持たないため、宣言が無いと
    #  名前による動的探索になり、C整数の引数も毎回 Python int に箱詰めされていた)
    #
    # The key is typed as object because the three specialisations accept
    # different key types; each one validates what it is given.
    # (キーが object なのは特殊化ごとに受け付ける型が異なるため。検証は各実装が行う)

    cpdef list common_prefix_predict(self, object key, npos_t from_id=0, int max_size=-1):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef list common_prefix_search(self, object key, npos_t from_id=0, int max_size=-1):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef int erase(self, object key, npos_t from_id=0):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef (int, size_t, npos_t) exact_match_search(self, object key, npos_t from_id=0):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef int set(self, object key, object value) except *:
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef object suffix(self, npos_t node_id, size_t length=0):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef (int,npos_t,size_t) traverse(self, object key, npos_t from_id=0, size_t pos=0):
        raise NotImplementedError("use one of the specialized trie classes")

    cpdef int update(self, object key, object delta=0):
        raise NotImplementedError("use one of the specialized trie classes")

### key borrowing
# These return a pointer into the key object itself, so the caller must keep a
# reference to that object alive for as long as the pointer is used. Every call
# site below does: the key is the argument it was handed.
# (返るのはキー自身の内部へのポインタなので、使用中はキーを生かしておく必要がある。
#  呼び出し側は引数として受け取ったキーを保持しているため条件を満たす)

cdef inline const char* key_as_utf8(object key, Py_ssize_t* length) except NULL:
    """Borrow a str's UTF-8 bytes.

    CPython keeps a UTF-8 representation on the object, and for an ASCII string
    that *is* the string's own storage, so nothing is copied or allocated.
    (CPython は UTF-8 表現をオブジェクト上に保持する。ASCII なら文字列自身の
     領域そのものなので、コピーも確保も発生しない)
    """
    if not PyUnicode_Check(key):
        raise TypeError("expected str, but given: %s" % type(key).__name__)
    return PyUnicode_AsUTF8AndSize(key, length)

cdef inline const char* key_as_bytes(object key, Py_ssize_t* length) except NULL:
    """Borrow a bytes object's buffer. (bytes のバッファを借りる)"""
    if not PyBytes_Check(key):
        raise TypeError("expected bytes, but given: %s" % type(key).__name__)
    length[0] = PyBytes_GET_SIZE(key)
    return PyBytes_AS_STRING(key)

### common functions

# Speculative buffer for an unbounded predict query. Both cedar entry points
# return the total number of matches even when the buffer was too small, so one
# call is enough whenever the results fit, and the exact size is known for the
# single retry when they do not.
# (predict の投機バッファ。cedar はバッファ不足でも総数を返すため、
#  収まれば1回で済み、収まらなくても正確な大きさで1回やり直すだけでよい)
cdef size_t _PREDICT_INITIAL_CAPACITY = 64

cdef list common_prefix_predict(base_trie trie, const char* key, size_t keylen, npos_t from_id=0, int max_size=-1):
    cdef vector[da[int].result_triple_type] result_vector
    cdef list result_list = []
    cdef da[int].result_triple_type r
    cdef size_t capacity
    cdef size_t ret
    cdef size_t i

    if max_size == 0:
        return result_list
    check_position(trie, from_id)
    if max_size > 0:
        capacity = <size_t>max_size
    else:
        capacity = _PREDICT_INITIAL_CAPACITY

    result_vector.resize(capacity)
    ret = trie.obj.commonPrefixPredict[da[int].result_triple_type] (
        key, &result_vector[0], capacity, keylen, from_id)
    if ret > capacity:
        if max_size > 0:
            # The caller asked for a bounded result. (上限指定ありなので切り詰める)
            ret = capacity
        else:
            # The return value is the exact size needed. (戻り値が必要な大きさそのもの)
            result_vector.resize(ret)
            ret = trie.obj.commonPrefixPredict[da[int].result_triple_type] (
                key, &result_vector[0], ret, keylen, from_id)

    for i in range(ret):
        r = result_vector[i]
        result_list.append( (trie.suffix(r.id, r.length), r.value, r.id) )
    return result_list

cdef list common_prefix_search(base_trie trie, const char* key, size_t keylen, npos_t from_id=0, int max_size=-1):
    cdef vector[da[int].result_triple_type] result_vector
    cdef list result_list = []
    cdef da[int].result_triple_type r
    cdef size_t capacity
    cdef size_t ret
    cdef size_t i

    # cedar advances one position per byte of the key, so a common prefix search
    # can never return more than len(key) results. Sizing the buffer to that
    # removes the counting pass entirely.
    # (キー1バイトにつき最大1件しか返らないため、数え上げの一巡が不要)
    if max_size == 0 or keylen == 0:
        return result_list
    check_position(trie, from_id)
    capacity = keylen
    if max_size > 0 and <size_t>max_size < capacity:
        capacity = <size_t>max_size

    result_vector.resize(capacity)
    ret = trie.obj.commonPrefixSearch[da[int].result_triple_type] (
        key, &result_vector[0], capacity, keylen, from_id)
    if ret > capacity:
        ret = capacity

    for i in range(ret):
        r = result_vector[i]
        result_list.append( (trie.suffix(r.id, r.length), r.value, r.id) )
    return result_list

cdef (int, size_t, npos_t) exact_match_search(base_trie trie, const char* key, size_t keylen, size_t from_id=0):
    cdef da[int].result_triple_type result
    check_position(trie, from_id)
    result = trie.obj.exactMatchSearch[da[int].result_triple_type](key, keylen, from_id)
    return result.value, result.length, result.id

cdef int exact_match_value(base_trie trie, const char* key, size_t keylen):
    """Point lookup returning the value alone, via cedar's ``T=int``
    specialization of ``exactMatchSearch``. The dict facade's get / in / [] /
    pop / setdefault need only the value, so building the
    ``(value, length, node_id)`` triple and boxing the length and node id
    would be pure overhead on the hottest path.
    (値のみを返すポイントルックアップ。dict ファサードの get / in / [] / pop /
     setdefault は値だけでよく、ホットな経路で三組の構築や長さ・ノードIDの
     ボックス化は不要なコストになる)"""
    return trie.obj.exactMatchSearch[int](key, keylen, 0)

cdef inline int check_position(base_trie trie, npos_t node_id) except -1:
    """Raise if ``node_id`` is not a position in use. (使用中の位置でなければ例外)

    Following such an id would read outside cedar's arrays. The root, which most
    calls start from, is always valid.
    (そのまま辿ると配列の範囲外を読む。大半の呼び出しの起点である根は常に有効)
    """
    if node_id != 0 and not trie.obj.valid_position(node_id):
        raise ValueError("node id %d is not a position in this trie" % node_id)
    return 0

cdef inline void reject_embedded_nul(const char* key, size_t keylen) except *:
    """Refuse a key containing a NUL byte. (NUL バイトを含むキーを拒否する)

    cedar stores short suffixes in a NUL terminated tail array, so such a key
    breaks that invariant. It does not merely read back wrong: inserting one and
    then inserting a key that shares its prefix corrupts memory and segfaults.
    Checking here keeps the cost on the write paths, where it is negligible
    next to the insertion itself.
    (cedar は NUL 終端の tail 配列に短い接尾辞を格納するため、不変条件が壊れる。
     読み出しが狂うだけでなく、接頭辞を共有するキーを続けて入れるとメモリ破壊で
     落ちる。検査は書き込み経路に限り、挿入自体に比べれば無視できる)
    """
    if memchr(key, 0, keylen) != NULL:
        raise ValueError(
            "key contains a NUL byte, which cedar uses internally as a "
            "terminator; such a key cannot be stored"
        )

cdef str reserved_value_message(int value):
    # (予約値を格納しようとしたときのメッセージ)
    return (
        "%d is reserved and cannot be stored: %d is base_trie.NO_VALUE and "
        "%d is base_trie.NO_PATH, which cedar uses to mean 'no value here' and "
        "'end of traversal'" % (value, _NO_VALUE, _NO_PATH)
    )

cdef inline void note_insertion(base_trie trie, const char* key, size_t keylen):
    """Record that a write is about to add a new key.

    Only consulted by running generators, so the extra lookup is skipped when
    there are none. Overwriting an existing key moves nothing and is allowed
    during iteration, as with the builtin dict.
    (新しいキーの追加を記録する。参照するのは走査中のジェネレータだけなので、
     無ければ検索を省く。既存キーの上書きは配置を変えないため、組み込みの dict と
     同じく走査中でも許す)
    """
    if trie._iterators > 0 and exact_match_value(trie, key, keylen) == _NO_VALUE:
        trie._version += 1

cdef inline int check_unchanged(base_trie trie, size_t version) except -1:
    """Raise if keys were added or removed since ``version``.
    (version 以降にキーの増減があれば例外を送出する)"""
    if trie._version != version:
        raise RuntimeError("trie changed during iteration")
    return 0

cdef int erase(base_trie trie, const char* key, size_t keylen, npos_t from_id):
    cdef int result
    check_position(trie, from_id)
    result = trie.obj.erase(key, keylen, from_id)
    if result == 0:
        trie._version += 1
    return result

cdef (int, npos_t, size_t) traverse(base_trie trie, const char* key, size_t keylen, npos_t from_id, size_t pos):
    cdef int result
    if pos > keylen:
        # cedar would read past the end of the key. (キーの末尾を越えて読んでしまう)
        raise ValueError("pos is beyond the end of the key")
    check_position(trie, from_id)
    result = trie.obj.traverse(key, from_id, pos, keylen)
    return result, from_id, pos

cdef int set(base_trie trie, const char* key, size_t keylen, int value) except *:
    cdef int* r
    if keylen == 0:
        raise KeyError("empty key is invalid")
    reject_embedded_nul(key, keylen)
    if value == _NO_VALUE or value == _NO_PATH:
        raise ValueError(reserved_value_message(value))
    note_insertion(trie, key, keylen)
    r = <int*>&trie.obj.update(key, keylen, value)
    r[0] = value
    return r[0]

cdef bytes suffix(base_trie trie, npos_t node_id, size_t length=0):
    cdef bytes buf
    if length == 0:
        return b''
    check_position(trie, node_id)
    # Must be a fresh object, since cedar writes into it. ``b'\0' * length`` is
    # not one for length 1: CPython hands back the shared one-byte constant, and
    # writing to that changed b'\0' for the whole process.
    # (cedar が書き込むため新規のオブジェクトが必須。b'\0' * 1 は CPython が共有する
    #  定数そのものを返すので、書き込むとプロセス全体の b'\0' が変わってしまう)
    buf = PyBytes_FromStringAndSize(NULL, <Py_ssize_t>length)
    if not trie.obj.suffix(PyBytes_AS_STRING(buf), length, node_id):
        raise ValueError("length exceeds the key ending at the node id")
    return buf

cdef int update(base_trie trie, const char* key, size_t keylen, int delta=0) except *:
    cdef int* r
    cdef int result
    cdef long long previous
    if keylen == 0:
        raise KeyError("empty key is invalid")
    reject_embedded_nul(key, keylen)
    note_insertion(trie, key, keylen)
    # The result is what matters here, not the delta: a legal delta can still
    # land on a reserved value. Checking afterwards costs one comparison,
    # whereas checking beforehand would cost a second lookup.
    # (問題になるのは加算結果。事前検査では余分なルックアップが要る)
    r = <int*>&trie.obj.update(key, keylen, delta)
    result = r[0]
    # Undoing the delta in a wider type gives the old value, unless the addition
    # wrapped around, in which case it falls outside the range of an int.
    # (広い型でデルタを引き戻すと元の値になる。加算が桁あふれしていれば int の範囲を外れる)
    previous = <long long>result - delta
    if previous > INT_MAX or previous < INT_MIN:
        # Undo the wrap-around as well. (桁あふれの分も戻す)
        r[0] = <int>(previous - (1LL << 32) if previous > 0 else previous + (1LL << 32))
        raise OverflowError("the updated value does not fit in a C int")
    if result == _NO_VALUE or result == _NO_PATH:
        # Roll the delta back so that no reserved value is left behind.
        # (予約値を残さないようデルタを巻き戻す)
        r[0] = <int>previous
        raise ValueError(reserved_value_message(result))
    return result

### lazy variants of the prefix queries
# Generator versions of common_prefix_search / common_prefix_predict. They
# reuse the same cedar primitives the dict facade's lazy iterators (node
# traversal, find()) use: traverse() for the stepped walk, begin()/next() for
# the subtree enumeration. Results are produced one at a time instead of
# materializing a list, with the same (key, value, node_id) triples in the
# same order as the list versions.
# (common_prefix_search / common_prefix_predict の遅延版。dict ファサードの
#  find() 等と同じく traverse() と begin()/next() を使用する。list 版と同じ
#  (key, value, node_id) の組を同じ順で1件ずつ生成する)

cdef inline const char* _borrow_key(base_trie trie, object key, Py_ssize_t* length) except NULL:
    """Borrow the key's buffer following the trie's key type.
    (トライのキー型に応じてキーのバッファを借りる。返すのは key 自身への借用)"""
    if isinstance(trie, bytes_trie):
        return key_as_bytes(key, length)
    return key_as_utf8(key, length)

def _iter_common_prefix_search(base_trie trie, object key, npos_t from_id, int max_size):
    cdef Py_ssize_t keylen
    cdef const char* buf
    cdef int value
    cdef int count = 0
    cdef npos_t node_id = from_id
    cdef size_t pos = 0
    cdef size_t limit
    cdef size_t version
    # The type check runs when the generator body first executes, and the
    # generator frame keeps `key` alive, so the borrowed buffer stays valid
    # for the whole iteration.
    # (型検査はジェネレータ本体の初回実行時に行われる。フレームが key を保持し
    #  続けるため、借用したバッファは反復中ずっと有効)
    buf = _borrow_key(trie, key, &keylen)
    # Matches the list version: an empty key can never be a strict prefix.
    # (list 版に合わせる。空キーは前置キーになり得ない)
    if keylen == 0 or max_size == 0:
        return
    check_position(trie, from_id)
    # traverse() consumes the key up to its `len` argument in one call, so
    # feed it a growing length: node_id/pos are in/out parameters, so each
    # call resumes at the node the previous one stopped at. This mirrors
    # cedar's own commonPrefixSearch, which is a loop of _find(key, from,
    # pos, pos + 1); node_id is the same tail-encoded cursor that cedar
    # stores into the results, so suffix() reconstructs the keys the same
    # way for both versions.
    # (traverse() は len 引数までのキーを1回で消費するため、長さを1ずつ伸ばしな
    #  がら再開する。node_id/pos は in/out なので直前のノードからの続きになる。
    #  cedar 本体の commonPrefixSearch が _find(key, from, pos, pos + 1) の
    #  ループであるのと同じ構造で、node_id も結果に記録されるのと同じ
    #  tail エンコードのカーソルなので、suffix() の復元も両版で同一になる)
    version = trie._version
    trie._iterators += 1
    try:
        for limit in range(1, keylen + 1):
            value = trie.obj.traverse(buf, node_id, pos, limit)
            if value == _NO_PATH:
                return
            # A key ends at this length only when the value is set.
            # (値が設定されているときだけ、この長さでキーが終端している)
            if value != _NO_VALUE:
                yield (trie.suffix(node_id, limit), value, node_id)
                count += 1
                if max_size > 0 and count >= max_size:
                    return
                check_unchanged(trie, version)
    finally:
        trie._iterators -= 1

def _iter_common_prefix_predict(base_trie trie, object key, npos_t from_id, int max_size):
    cdef Py_ssize_t keylen
    cdef const char* buf
    cdef int value
    cdef int count = 0
    cdef npos_t node_id
    cdef npos_t subtree_root
    cdef size_t length
    cdef size_t version
    buf = _borrow_key(trie, key, &keylen)
    if max_size == 0:
        return
    check_position(trie, from_id)
    # Walk the prefix once to find the subtree it ends at.
    # (プレフィックスを一度たどり、その終端の部分木を得る)
    subtree_root = from_id
    length = 0
    value = trie.obj.traverse(buf, subtree_root, length, <size_t>keylen)
    if value == _NO_PATH:
        return
    # Enumerate the stored keys below that subtree root, the same way cedar's
    # own commonPrefixPredict does: begin() is handed 0 as the length, so the
    # key field of every yielded triple is the part of the key *below* the
    # queried prefix, exactly as the list version returns.
    # (部分木の根の下を列挙。cedar 本体の commonPrefixPredict と同じく begin()
    #  には 0 を渡す。これにより各要素の key フィールドはプレフィックスより
    #  下の部分のみになり、list 版と同一の返り値になる)
    version = trie._version
    trie._iterators += 1
    try:
        value, node_id, length = trie.begin(subtree_root, 0)
        while value != _NO_PATH:
            yield (trie.suffix(node_id, length), value, node_id)
            count += 1
            if max_size > 0 and count >= max_size:
                return
            check_unchanged(trie, version)
            value, node_id, length = trie.next(node_id, length, subtree_root)
    finally:
        trie._iterators -= 1

### specialized trie classes

cdef class bytes_trie(base_trie):
    '''specialized trie class using bytes (standard)'''

    def __cinit__(self):
        pass

    cpdef list common_prefix_predict(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return common_prefix_predict(self, buf, <size_t>keylen, from_id, max_size)

    cpdef list common_prefix_search(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return common_prefix_search(self, buf, <size_t>keylen, from_id, max_size)

    cpdef int erase(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return erase(self, buf, <size_t>keylen, from_id)

    cpdef (int, size_t, npos_t) exact_match_search(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return exact_match_search(self, buf, <size_t>keylen, from_id)

    cpdef int set(self, object key, object value) except *:
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return set(self, buf, <size_t>keylen, value_to_int(value))

    cpdef object suffix(self, npos_t node_id, size_t length=0):
        return suffix(self, node_id, length)

    cpdef (int,npos_t,size_t) traverse(self, object key, npos_t from_id=0, size_t pos=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return traverse(self, buf, <size_t>keylen, from_id, pos)

    cpdef int update(self, object key, object delta=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_bytes(key, &keylen)
        return update(self, buf, <size_t>keylen, value_to_int(delta))

cdef class str_trie(base_trie):
    '''specialized trie class using python standard str'''

    def __cinit__(self):
        pass

    cpdef list common_prefix_predict(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return common_prefix_predict(self, buf, <size_t>keylen, from_id, max_size)

    cpdef list common_prefix_search(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return common_prefix_search(self, buf, <size_t>keylen, from_id, max_size)

    cpdef int erase(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return erase(self, buf, <size_t>keylen, from_id)

    cpdef (int, size_t, npos_t) exact_match_search(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return exact_match_search(self, buf, <size_t>keylen, from_id)

    cpdef int set(self, object key, object value) except *:
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return set(self, buf, <size_t>keylen, value_to_int(value))

    cpdef object suffix(self, npos_t node_id, size_t length=0):
        return bytes_to_str( suffix(self, node_id, length) )

    cpdef (int,npos_t,size_t) traverse(self, object key, npos_t from_id=0, size_t pos=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return traverse(self, buf, <size_t>keylen, from_id, pos)

    cpdef int update(self, object key, object delta=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return update(self, buf, <size_t>keylen, value_to_int(delta))

cdef class unicode_trie(base_trie):
    '''specialized trie class using python unicode string'''

    def __cinit__(self):
        pass

    cpdef list common_prefix_predict(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return common_prefix_predict(self, buf, <size_t>keylen, from_id, max_size)

    cpdef list common_prefix_search(self, object key, npos_t from_id=0, int max_size=-1):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return common_prefix_search(self, buf, <size_t>keylen, from_id, max_size)

    cpdef int erase(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return erase(self, buf, <size_t>keylen, from_id)

    cpdef (int, size_t, npos_t) exact_match_search(self, object key, npos_t from_id=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return exact_match_search(self, buf, <size_t>keylen, from_id)

    cpdef int set(self, object key, object value) except *:
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return set(self, buf, <size_t>keylen, value_to_int(value))

    cpdef object suffix(self, npos_t node_id, size_t length=0):
        return bytes_to_unicode( suffix(self, node_id, length) )

    cpdef (int,npos_t,size_t) traverse(self, object key, npos_t from_id=0, size_t pos=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return traverse(self, buf, <size_t>keylen, from_id, pos)

    cpdef int update(self, object key, object delta=0):
        cdef Py_ssize_t keylen
        cdef const char* buf = key_as_utf8(key, &keylen)
        return update(self, buf, <size_t>keylen, value_to_int(delta))

### utility classes

cdef class node:
    """
    cursor pointing at a node of a trie
    """
    cdef readonly npos_t id
    cdef readonly npos_t root
    cdef readonly size_t length
    cdef base_trie trie

    def __cinit__(self, base_trie trie not None, npos_t id, size_t length, npos_t root=0):
        self.trie = trie
        self.id = id
        self.length = length
        self.root = root

    cpdef key(self):
        return self.trie.suffix(self.id, self.length)

    cpdef int value(self):
        return self.trie.exact_match_search(self.key(), self.root)[0]

    #cpdef (npos_t,size_t) track(self):
    #    return self.id, self.length

    cpdef (npos_t,size_t,npos_t) track(self):
        return self.id, self.length, self.root

    def traverse(self, key):
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        cdef npos_t root
        cdef base_trie trie = self.trie
        cdef size_t version = trie._version
        trie._iterators += 1
        try:
            value, root, length = trie.traverse(key, self.id)
            if value != _NO_PATH:
                value, node_id, length = trie.begin(root, length)
            while value != _NO_PATH:
                yield value, node_id, length
                check_unchanged(trie, version)
                value, node_id, length = trie.next(node_id, length, root)
        finally:
            trie._iterators -= 1

    def find_nodes(self, key):
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        for value, node_id, length in self.traverse(key):
            yield node(self.trie, node_id, length, self.id)

    cpdef node get_node(self, key):
        cdef int value
        cdef size_t length
        cdef npos_t node_id
        value, length, node_id = self.trie.exact_match_search(key, self.id)
        if value == _NO_PATH or value == _NO_VALUE:
            return None
        else:
            return node(self.trie, node_id, length, self.id)

    def __repr__(self):
        return "pycedar.node(trie=%s, id=%s, length=%s, root=%s)" % (self.trie, self.id, self.length, self.root)

    def __str__(self):
        #return self.key()
        return repr(self.key())


### unpickling factories
# Referenced by __reduce__ above. Kept as module-level functions because pickle
# stores the callable itself, which for a cdef class would embed the class in
# the pickle by value semantics Cython does not provide.
# (__reduce__ から参照される。cdef クラスでは実現できない値渡しセマンティクスに
#  なるのを避けるため、モジュールレベル関数として置く)

cdef object _instance_state(object obj):
    """Return the attributes a subclass added, as ``object.__reduce_ex__`` does.

    (サブクラスが加えた属性を、object.__reduce_ex__ と同じ形で返す)
    """
    getstate = getattr(obj, '__getstate__', None)
    if getstate is not None:
        # object has one since Python 3.11. (Python 3.11 からは object にもある)
        return getstate()
    state = getattr(obj, '__dict__', None) or None
    slots = {name: getattr(obj, name)
             for name in _copyreg._slotnames(type(obj)) if hasattr(obj, name)}
    return (state, slots) if slots else state


cdef tuple _with_state(object obj, object rebuild, tuple args):
    """Build the result of ``__reduce__``, leaving out an empty state.

    (__reduce__ の戻り値を組み立てる。属性が無ければ状態を省く)
    """
    state = _instance_state(obj)
    return (rebuild, args) if state is None else (rebuild, args, state)


def _trie_from_image(type cls, bytes image):
    """Rebuild a trie from a serialized image (pickle support).
    (直列化イメージからトライを復元する。pickle 対応用)"""
    t = cls()
    if t.loads(image) < 0:
        raise ValueError("invalid pycedar image data")
    return t


def _dict_from_image(type key_type, bytes image, type cls=dict):
    """Rebuild a pycedar.dict from a serialized image (pickle support).

    Pickles written up to 0.6.4 do not name the class. ``__init__`` and
    ``__new__`` of a subclass are not called, since their arguments are unknown.
    (直列化イメージから pycedar.dict を復元する。pickle 対応用。0.6.4 までの
     pickle にはクラスの指定が無い。サブクラスの __init__ と __new__ は、引数が
     分からないため呼ばない)"""
    if not issubclass(cls, dict):
        raise TypeError("%s is not a subclass of pycedar.dict" % cls.__name__)
    d = dict.__new__(cls, key_type)
    if d.loads(image) < 0:
        raise ValueError("invalid pycedar image data")
    return d


cdef class dict:
    """
    python dict-like class
    """

    cdef readonly base_trie trie
    cdef readonly node root
    cdef readonly object type
    cdef readonly object fallback_cast

    def __cinit__(self, type type=str):
        """
        constructor
        :param type: string type (str, bytes, unicode), default value is str
        :return: pycedar.dict object
        """
        if type is str:
            self.trie = str_trie()
            self.fallback_cast = to_str
        elif type is bytes:
            # should be python3
            self.trie = bytes_trie()
            self.fallback_cast = to_bytes
        elif type is unicode:
            # should be python2
            self.trie = unicode_trie()
            self.fallback_cast = to_unicode
        else:
            raise TypeError("expected type as str or bytes, but given: %s" % type.__name__)
        self.root = node(self.trie, 0, 0)
        self.type = type

    @classmethod
    def __class_getitem__(cls, item):
        """Allow ``pycedar.dict[str]`` in annotations. (型注釈での添字表記を許す)"""
        return _GenericAlias(cls, item)

    cpdef clear(self):
        """
        clear all the strings
        """
        self.trie.clear()

    def find(self, key):
        """
        yield all string with prefix string `key` and its value
        :param key: prefix string
        :return: generator yielding tuple of (string key, int value)
        """
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        for value, node_id, length in self.root.traverse(key):
            yield self.trie.suffix(node_id, length), value

    def find_keys(self, key):
        """
        yield all the string with prefix string `key`
        :param key: prefix string
        :return: generator yielding key string
        """
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        for value, node_id, length in self.root.traverse(key):
            yield self.trie.suffix(node_id, length)

    def find_values(self, key):
        """
        find all the string with prefix string `key` and yield their values
        :param key: prefix string
        :return: generator yielding int value
        """
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        for value, node_id, length in self.root.traverse(key):
            yield value

    cdef int _value(self, object key):
        """Look up ``key``'s value without building the search triple.

        Private (cdef, invisible to Python): the public
        ``exact_match_search()`` stays the way to get length and node id.
        (三組を組み立てず値のみ引く内部ヘルパー。長さやノードIDが要る場合は
         公開の exact_match_search() を使う)
        """
        cdef Py_ssize_t keylen
        cdef const char* buf = _borrow_key(self.trie, key, &keylen)
        return exact_match_value(self.trie, buf, <size_t>keylen)

    cpdef object get(self, object key, object default=base_trie.NO_VALUE):
        """
        get int value associated with `key` string
        :param key: key string
        :param default: value returned when `key` not found (default value is pycedar.base_trie.NO_VALUE)
        :return: if `key` string is found, return its associated int value, otherwise `default`
        """
        cdef int value
        value = self._value(key)
        if value == _NO_VALUE or value == _NO_PATH:
            return default
        return value

    cpdef node get_node(self, object key):
        """
        get node object associated with `key` string
        :param key: key string
        :return: node object, or None if `key` is absent or carries no value
        """
        #return self.trie.get_node(key)
        return self.root.get_node(key)

    cpdef keys(self):
        """
        :return: generator yielding all the key strings
        """
        return self.find_keys(self.type())

    cpdef items(self):
        """
        :return: generator yielding each tuple of (key string, int value)
        """
        return self.find(self.type())

    cpdef int load(self, object filepath, str mode = 'rb'):
        """
        load trie data from `filepath`
        :param filepath: file path to load trie data (str or os.PathLike)
        :param mode: file open mode
        """
        return self.trie.open(filepath, mode)

    cpdef nodes(self):
        """
        :return: generator yielding all the nodes
        """
        return self.root.find_nodes(self.type())

    cpdef int save(self, object filepath, str mode = 'wb', bool shrink=True):
        """
        save trie data into `filepath`
        :param filepath: file path to write trie data (str or os.PathLike)
        :param mode:  file open mode
        :param shrink: whether to compact the tail array first
        """
        return self.trie.save(filepath, mode, shrink)

    cpdef bytes dumps(self, bool shrink=True):
        """
        serialize the trie image into bytes (see pycedar.base_trie.dumps)
        :param shrink: whether to compact the tail array first
        :return: bytes object holding the serialized trie image
        """
        return self.trie.dumps(shrink)

    cpdef int loads(self, object data):
        """
        replace the trie with a serialized image (see pycedar.base_trie.loads)
        :param data: bytes-like object holding an image produced by dumps() or save()
        :return: 0 on success, -1 on malformed input (the current contents are kept)
        """
        return self.trie.loads(data)

    cpdef int set(self, object key, object value) except *:
        """
        set value associating with `key` string
        :param key: key string
        :param value: int value
        """
        return self.trie.set(key, value)

    cpdef int setdefault(self, object key, object value=0) except *:
        """
        if `key` string is not found, set associating int value
        :param key:  key string
        :param value: int value
        :return: if `key` string is not found, return new int value, otherwise existing int value
        """
        cdef int result
        # Checked even when the key exists, so that a wrong type does not go
        # unnoticed until the first missing key.
        # (キーが既にあっても検査する。型の誤りに早く気づけるようにするため)
        cdef int converted = value_to_int(value)
        result = self._value(key)
        if result == _NO_VALUE or result == _NO_PATH:
            result = self.set(key, converted)
        return result

    cpdef int update(self, object key, object delta=0):
        """
        register `key` string and update associating value with delta (adding to existing value)
        :param key: key string
        :param delta: differential int value (default is 0)
        :return: updated int value associating with `key` string
        """
        return self.trie.update(key, delta)

    cpdef object pop(self, object key, object default=_POP_MISSING):
        """
        remove `key` and return its value, like dict.pop
        :param key: key string
        :param default: value returned when `key` is not found; when omitted,
                        a missing key raises KeyError
        :return: the value `key` carried, or `default`
        """
        cdef int value = self._value(key)
        if value == _NO_VALUE or value == _NO_PATH:
            if default is _POP_MISSING:
                raise KeyError(key)
            return default
        # The lookup above found the key, so the erase cannot fail; the check
        # stays as a backstop against a malformed trie image.
        # (直前の検索で見つかっているため失敗はありえないが、不正なイメージ対策の
        #  保険として残す)
        if self.trie.erase(key) < 0:
            raise KeyError(key)
        return value

    cpdef tuple popitem(self):
        """
        remove and return the first (key, value) pair in the trie's enumeration
        order, which is sorted-key order. Note this differs from dict.popitem,
        which pops the most recently inserted item: a trie keeps no insertion
        order, so the lexicographically smallest remaining key is returned.
        (列挙順 = ソート順で最初の (キー, 値) を取り除いて返す。トライは挿入順を
         保持しないため、dict.popitem と異なり辞書順で最小の残存キーが返る)
        :return: tuple of (key string, int value)
        """
        cdef int value
        cdef npos_t node_id
        cdef size_t length
        value, node_id, length = self.trie.begin(0, 0)
        if value == _NO_PATH:
            raise KeyError("popitem(): dictionary is empty")
        key = self.trie.suffix(node_id, length)
        if self.trie.erase(key) < 0:
            raise KeyError(key)
        return key, value

    cpdef values(self):
        """
        :return: generator yielding all the int values associating with registered keys
        """
        return self.find_values(self.type())

    def __len__(self):
        return self.trie.num_keys()

    def __contains__(self, key):
        cdef int value = self._value(key)
        if value == _NO_VALUE or value == _NO_PATH:
            return False
        return True

    def __iter__(self):
        return self.keys()

    def __delitem__(self, key):
        if self.trie.erase(key) < 0:
            raise KeyError(key)

    def __getitem__(self, key):
        cdef int value
        value = self._value(key)
        if value == _NO_VALUE or value == _NO_PATH:
            raise KeyError(key)
        return value

    def __setitem__(self, key, value):
        self.trie.set(key, value)

    def __reduce__(self):
        # Pickle through the serialized image, carrying the key type so that
        # the rebuilt dict enforces the same key type.
        # (直列化イメージ経由で pickle 化する。キー型も渡し、復元後に同じ型検査が
        #  働くようにする)
        if type(self) is dict:
            # Leaves out the class, so that older versions can read it.
            # (クラスを省き、古い版でも読めるようにする)
            return (_dict_from_image, (self.type, self.dumps()))
        return _with_state(self, _dict_from_image,
                           (self.type, self.dumps(), self.__class__))

    def __repr__(self):
        """Dict-like repr, capped to keep huge tries readable.
        (dict 風の repr。巨大トライでも読めるよう表示件数を制限する)

        Shows the first ``pycedar._REPR_MAX_ITEMS`` pairs in sorted-key order
        followed by ``...`` when the trie holds more than that.
        (ソート順の先頭 _REPR_MAX_ITEMS 件を表示し、それ以上ある場合は
         ``...`` を付ける)
        """
        cdef Py_ssize_t shown = 0
        pairs = []
        for key, value in self.items():
            if shown >= _REPR_MAX_ITEMS:
                # The trie holds more than we show; mark the truncation.
                # (表示上限を超えたため省略記号を付ける)
                pairs.append('...')
                break
            pairs.append('%r: %d' % (key, value))
            shown += 1
        if not pairs:
            return 'pycedar.dict({})'
        return 'pycedar.dict({%s})' % ', '.join(pairs)
