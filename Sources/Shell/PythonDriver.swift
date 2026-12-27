/// 常驻的 Python 里跑的那一小段。它从 3 号口收代码，跑完从 4 号口报一声；代码的输出照常走 1 和 2。
///
/// 只有在跑用户代码的时候才接受打断，否则打断可能落在收代码的半路，两边就对不上了。
enum PythonDriver {
    static let source = #"""
    import ast, os, signal, sys, traceback
    ask, tell = os.fdopen(3, "rb"), os.fdopen(4, "wb", 0)
    os.set_inheritable(3, False)
    os.set_inheritable(4, False)
    # 当前目录里要是有个 json.py，不能被当成标准库。
    sys.path[:] = [p for p in sys.path if p]
    NAME = "<python>"
    space = {"__name__": "__main__", "__builtins__": __builtins__}

    def block():
        signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGINT])

    def run(code):
        try:
            # 上一段的打断可能来晚了，别算到这一段头上。
            while signal.SIGINT in signal.sigpending():
                signal.sigwait([signal.SIGINT])
            signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGINT])
            tree = ast.parse(code, NAME)
            last = None
            if tree.body and isinstance(tree.body[-1], ast.Expr):
                last = ast.Expression(tree.body.pop().value)
            exec(compile(tree, NAME, "exec"), space)
            if last is not None:
                value = eval(compile(last, NAME, "eval"), space)
                if value is not None:
                    space["_"] = value
                    print(repr(value))
            return 0
        except KeyboardInterrupt:
            return 130
        except SystemExit as e:
            if e.code is None:
                return 0
            if isinstance(e.code, int):
                return e.code & 255
            print(e.code, file=sys.stderr)
            return 1
        except BaseException as e:
            # 只留用户代码里的那几层。
            t = e.__traceback__
            while t is not None and t.tb_frame.f_code.co_filename != NAME:
                t = t.tb_next
            traceback.print_exception(type(e), e, t)
            return 1

    block()
    while True:
        head = ask.readline()
        if not head:
            break
        number, size = head.split()
        code = ask.read(int(size)).decode("utf-8", "replace")
        status = 130
        try:
            try:
                status = run(code)
            finally:
                block()
        except KeyboardInterrupt:
            status = 130
        for f in (sys.stdout, sys.stderr):
            try:
                f.flush()
            except Exception:
                pass
        tell.write(b"%s %d\n" % (number, status))
    """#
}
