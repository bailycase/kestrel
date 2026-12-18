#if os(macOS)
import Foundation
import JavaScriptCore

/// Runs only in a disposable helper process. Never install native callbacks
/// in the JS context: the parent validates the messages it sends over stdio.
public enum CodemodeWorker {
    public static let argument = "--internal-codemode-worker"

    public static func run() -> Never {
        guard let line = readLine(), let context = JSContext(),
              let start = context.evaluateScript(bootstrap),
              let step = start.call(withArguments: [line]), !step.isUndefined else { exit(1) }
        while let value = step.call(withArguments: ["[]"]), !value.isUndefined,
              let frame = value.toString(), frame.utf8.count <= 2 * 1024 * 1024 {
            FileHandle.standardOutput.write(Data((frame + "\n").utf8))
            guard let replies = readLine() else { exit(0) }
            guard let accepted = step.call(withArguments: [replies]), !accepted.isUndefined else { exit(1) }
        }
        exit(1)
    }

    private static let bootstrap = #"""
    input => {
      const {script, names} = JSON.parse(input);
      const encode = JSON.stringify, decode = JSON.parse;
      const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
      const pending = new Map();
      const tools = Object.create(null);
      let batch = [], output = '', count = 0, done = false, error = null;
      function text(value) {
        if (value === undefined) return;
        const item = typeof value === 'string' ? value : encode(value);
        if (item !== undefined) {
          if (output.length + item.length >= 16000) throw new Error('script output exceeds 16000 characters; filter it first');
          output += (output ? '\n' : '') + item;
        }
      }
      for (const name of names) {
        tools[name] = (args = {}) => new Promise((resolve, reject) => {
          if (done || count >= 128) return reject(new Error('script tool limit reached'));
          if (!args || typeof args !== 'object' || Array.isArray(args)) return reject(new Error('tool arguments must be an object'));
          const json = encode(args);
          if (json.length > 120000) return reject(new Error('tool arguments too large'));
          const id = ++count;
          pending.set(id, {resolve, reject});
          batch.push({id, name, arguments: json});
        });
      }
      const console = Object.freeze({log: (...items) => text(items.map(x => typeof x === 'string' ? x : encode(x)).join(' '))});
      const finish = e => {
        // JavaScriptCore can quote an entire operand before explaining the failure.
        const message = String(e);
        error = message.length <= 2048 ? message : message.slice(0, 1020) + ' … ' + message.slice(-1020);
        done = true;
      };
      try {
        const run = new AsyncFunction('tools', 'text', 'console', 'ALL_TOOLS', '"use strict";\n' + script);
        run(Object.freeze(tools), text, console, Object.freeze(names)).then(value => {
          try { text(value); done = true; } catch (e) { finish(e); }
        }, finish);
      } catch (e) {
        // JavaScriptCore adds two constructor lines, then our strict-mode directive.
        const line = e.line - 3;
        if (e instanceof SyntaxError && Number.isInteger(line) && line > 0) {
          const last = script.split(/\r\n|[\n\r\u2028\u2029]/).length;
          const location = line > last ? `at end of script (line ${last})` : `at script line ${line}`;
          finish(`SyntaxError ${location}: ${e.message}`);
        } else { finish(e); }
      }
      return replies => {
        for (const reply of decode(replies)) {
          const task = pending.get(reply.id);
          if (!task) continue;
          pending.delete(reply.id);
          if (reply.error) task.reject(new Error(reply.content));
          else task.resolve(reply.content);
        }
        // The JSCore API drains the resulting promise jobs when this call returns.
        if (replies !== '[]') return '{}';
        const calls = done ? [] : batch.splice(0, 8);
        // The parent consumes accumulated text only on the terminal frame.
        return encode({done, error, output: done ? output : '', calls});
      };
    }
    """#
}
#endif
