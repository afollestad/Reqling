// `rq.expect`: the common subset of Chai's BDD assertions, so scripts written for Postman's `pm.expect` read the same.
// An assertion this subset lacks throws a clear "not supported" error rather than passing silently.
'use strict';
(function (internals) {
  const { describe, fail, trimmed } = internals;

  const chainWords = new Set([
    'to', 'be', 'been', 'is', 'that', 'which', 'and', 'has', 'have', 'with', 'at', 'of', 'same', 'but', 'does', 'still', 'also',
  ]);
  const methodAssertions = new Set([
    'equal', 'equals', 'eq', 'eql', 'eqls', 'include', 'includes', 'contain', 'contains', 'property', 'a', 'an',
    'above', 'gt', 'greaterThan', 'below', 'lt', 'lessThan', 'least', 'gte', 'most', 'lte', 'within', 'match', 'matches',
    'lengthOf', 'length', 'oneOf', 'keys', 'key', 'members', 'instanceOf', 'instanceof', 'string', 'satisfy', 'satisfies',
    'closeTo', 'approximately', 'throw', 'throws',
  ]);
  /// All that can be judged of a promise nobody awaited.
  const typeAssertions = new Set(['a', 'an', 'instanceOf', 'instanceof']);
  /// What a Proxy must let through untouched, so awaiting, logging, or serializing an assertion never throws.
  const passThrough = new Set(['then', 'toJSON', 'constructor', 'inspect', 'valueOf', 'toString', 'nodeType', 'asymmetricMatch']);

  /// Whether each item of `left` pairs with an item of its own in `right`, in any order.
  function pairsOff(left, right, equal) {
    const rest = Array.from(right);
    return left.length === rest.length && left.every((item) => {
      const index = rest.findIndex((other) => equal(item, other));
      if (index >= 0) {
        rest.splice(index, 1);
      }
      return index >= 0;
    });
  }

  const typedArray = Object.getPrototypeOf(Uint8Array);
  /// Types whose content a script can't read without using it up, or at all, so each equals only itself.
  const unreadable = /^(weak(map|set|ref)|generator|.* iterator)$/;

  function typeName(value) {
    return typeof value === 'object' ? Object.prototype.toString.call(value).slice(8, -1).toLowerCase() : typeof value;
  }

  const isPromise = (value) => typeName(value) === 'promise';
  const notAwaited = 'expected a value, but got a promise; await it first';

  /// Refuses to compare a promise nobody awaited, or a function nobody called with a value: either differs from what it
  /// would have given, and so would hold after `not`.
  function refuseUnsettled(left, right, refuse) {
    if (isPromise(left) || isPromise(right)) {
      refuse(notAwaited);
    }
    const functions = [left, right].filter((value) => typeof value === 'function');
    if (functions.length === 1 && ![left, right].some((value) => value === null || value === undefined)) {
      refuse('expected a value, but got a function; call it first');
    }
  }

  /// As one made from a variable that isn't set, it matches everything.
  const isEmptyPattern = (pattern) => new RegExp(pattern).source === '(?:)';

  /// What `Object.keys` doesn't show of a value, as text to compare; `undefined` when its keys say it all.
  function hiddenContent(value) {
    if (value instanceof Date || value instanceof Number || value instanceof String || value instanceof Boolean) {
      return String(value.valueOf());
    }
    if (value instanceof RegExp || value instanceof Error || typeName(value).startsWith('temporal.')) {
      return String(value);
    }
    if (value instanceof ArrayBuffer) {
      return new Uint8Array(value).join();
    }
    if (value instanceof DataView) {
      return new Uint8Array(value.buffer, value.byteOffset, value.byteLength).join();
    }
    return value instanceof typedArray ? value.join() : undefined;
  }

  function deepEqual(left, right, refuse, seen) {
    if (Object.is(left, right)) {
      return true;
    }
    refuseUnsettled(left, right, refuse);
    if (typeof left !== 'object' || typeof right !== 'object' || left === null || right === null) {
      return false;
    }
    const pairs = seen || [];
    if (pairs.some(([a, b]) => a === left && b === right)) {
      return true;
    }
    pairs.push([left, right]);
    const type = typeName(left);
    if (type !== typeName(right) || unreadable.test(type) || hiddenContent(left) !== hiddenContent(right)) {
      return false;
    }
    if (left instanceof Set || left instanceof Map) {
      // A pair that turns out to differ says nothing about the next one tried, so each starts from the pairs so far.
      return pairsOff(Array.from(left), right, (a, b) => deepEqual(a, b, refuse, pairs.slice()));
    }
    if (type === 'array') {
      // By its items alone, since a regular expression's match has properties beside them.
      return left.length === right.length && Array.from(left).every((item, index) => deepEqual(item, right[index], refuse, pairs));
    }
    const leftKeys = Object.keys(left);
    return leftKeys.length === Object.keys(right).length
      && leftKeys.every((key) => Object.prototype.hasOwnProperty.call(right, key) && deepEqual(left[key], right[key], refuse, pairs));
  }

  /// The names in a path such as `a.b[0]["c"]`, in which a backslash keeps a dot or bracket in its name; `null` when
  /// it isn't one.
  function pathNames(path) {
    const token = /\.?((?:\\.|[^.[\]\\])+)|\[(\d+)\]|\[(["'])(.*?)\3\]/y;
    const names = [];
    while (token.lastIndex < path.length) {
      const match = token.exec(path);
      if (match === null) {
        return null;
      }
      names.push(match[1] !== undefined ? match[1].replace(/\\(.)/g, '$1') : match[2] !== undefined ? match[2] : match[4]);
    }
    return names.length === 0 ? null : names;
  }

  const showLimit = 200;
  const cut = (text) => (text.length > showLimit ? trimmed(text, showLimit) : text);

  /// The text for a number, or for a value whose JSON wouldn't say what it is; `undefined` for any other. `shown` holds
  /// the collections shown so far, so a cycle through one ends.
  function named(value, shown) {
    if (typeof value === 'number' || value instanceof RegExp || value instanceof Error || (value instanceof Date && Number.isNaN(value.getTime()))) {
      return String(value);
    }
    const kind = Object.prototype.toString.call(value).slice(8, -1);
    if (value instanceof Set || value instanceof Map) {
      if (shown.has(value)) {
        return '[Circular]';
      }
      shown.add(value);
      // Cut as the whole is, since each collection around this one escapes its text again, doubling it.
      return cut(`${kind} ${describeNaming(Array.from(value), shown).replace(/\n\s*/g, '')}`);
    }
    if (isPromise(value)) {
      return kind;
    }
    return value instanceof ArrayBuffer || ArrayBuffer.isView(value) ? `${kind} [${hiddenContent(value)}]` : undefined;
  }

  const describeNaming = (value, shown) => describe(value, (item) => (Number.isFinite(item) ? undefined : named(item, shown)));

  /// `value` as a failure shows it.
  function show(value) {
    if (typeof value === 'string') {
      return JSON.stringify(value);
    }
    const shown = new Set();
    return cut(named(value, shown) || describeNaming(value, shown));
  }

  /// The length or size of `value`, or how many keys an object has; `undefined` for anything else.
  function sizeOf(value) {
    if (typeof value === 'string' || Array.isArray(value) || value instanceof typedArray) {
      return value.length;
    }
    if (value instanceof Map || value instanceof Set) {
      return value.size;
    }
    if (value instanceof ArrayBuffer) {
      return value.byteLength;
    }
    return typeName(value) === 'object' ? Object.keys(value).length : undefined;
  }

  /// An assertion's method, on which reading a name it lacks, as in `.to.be.an.array`, throws rather than giving
  /// `undefined`, which would check nothing.
  function refusingOthers(method, name, refuse) {
    return new Proxy(method, {
      get(target, key) {
        if (typeof key === 'symbol' || key in target || passThrough.has(key)) {
          return target[key];
        }
        return refuse(`${name}.${key}`);
      },
    });
  }

  /// An assertion about `state.actual`, named `subject` in what it refuses. `extend` gives it assertions of its own, as
  /// `{ methods, properties }`, from its `check` and `refuse`. Each word reads on to a new one, so an expectation a
  /// script keeps never changes under it.
  function assertion(state, subject, extend) {
    // A property read from the subject is a value like any other, without what `extend` gives.
    const reading = (changes) => ('actual' in changes ? assertion({ ...state, ...changes }, anyValue) : assertion({ ...state, ...changes }, subject, extend));

    /// Reads on with `changes`, or throws when the assertion doesn't hold, saying what `positive`, or after `not`
    /// `negative`, returns: showing a large value is slow, and most assertions hold.
    function check(passed, positive, negative, changes = {}) {
      if (passed === state.negate) {
        throw new Error(state.label + (state.negate ? negative() : positive()));
      }
      return reading(changes);
    }

    /// Throws even after `not`, for what this assertion can't judge either way.
    const refuse = (message) => fail(state.label + message);
    const refuseName = (name) => refuse(`${subject}.${name} is not supported in Reqling scripts.`);

    /// Refuses a comparison JavaScript would make by converting, as `null >= 0` is true, and one with `NaN` or an invalid
    /// date, which is false every way round and so would hold after `not`.
    function checkOrdered(...bounds) {
      const type = typeName(state.actual);
      if ((type !== 'number' && type !== 'date') || Number.isNaN(Number(state.actual))) {
        refuse(`expected ${show(state.actual)} to be a number or a date`);
      }
      for (const bound of bounds) {
        if (typeName(bound) !== type || Number.isNaN(Number(bound))) {
          refuse(`expected ${show(bound)} to be a ${type}, to compare with ${show(state.actual)}`);
        }
      }
    }

    /// The property `name` of `target`, by the flags read so far.
    function propertyOf(target, name) {
      if (typeof name !== 'string' && typeof name !== 'number' && (typeof name !== 'symbol' || state.nested)) {
        refuse(`expected ${show(name)} to be a property's name`);
      }
      if (target === null || target === undefined) {
        refuse(`expected ${show(target)} to be something with properties`);
      }
      const names = !state.nested ? [name] : pathNames(String(name)) || refuse(`expected ${show(name)} to be a path such as "a.b[0]"`);
      let value = target;
      for (const next of names) {
        if (value === null || value === undefined) {
          return { has: false, value: undefined };
        }
        const has = state.own ? Object.prototype.hasOwnProperty.call(value, next) : next in Object(value);
        // `response.json` without its `()` has a `name` of its own, and neither it, a promise, nor JSON nobody parsed
        // has the names inside, which would hold after `not`.
        if (typeof value === 'function' || isPromise(value) || (!has && Object(value) !== value)) {
          refuse(`expected ${show(value)} to be an object, to look for its property ${show(next)}`);
        }
        if (!has) {
          return { has: false, value: undefined };
        }
        value = value[next];
      }
      return { has: true, value };
    }

    /// `holds`, but refuses after `not` for a promise or function of another type, as what it gives may be of the one asked about.
    function typeHolds(holds) {
      if (state.negate && !holds) {
        refuseUnsettled(state.actual, true, refuse);
      }
      return holds;
    }

    /// `NaN` is the same as itself, unlike in Chai, so `.to.not.equal(NaN)` fails for one.
    function isSame(left, right) {
      if (state.deep) {
        return deepEqual(left, right, refuse);
      }
      if (left === right || (Number.isNaN(left) && Number.isNaN(right))) {
        return true;
      }
      refuseUnsettled(left, right, refuse);
      return false;
    }

    /// `value` as text, refusing one whose text nobody wrote, such as "undefined" for a property that's missing, or a
    /// method's source for `response.text` without its `()`.
    function textOf(value) {
      const isText = value !== undefined && typeof value !== 'object' && typeof value !== 'function';
      return isText ? String(value) : refuse(`expected ${show(value)} to be text`);
    }

    function includes(container, item) {
      if (typeof container === 'string') {
        return container.includes(textOf(item));
      }
      if (Array.isArray(container) || container instanceof Set || container instanceof Map) {
        return Array.from(container.values()).some((element) => isSame(element, item));
      }
      if (container !== null && typeof container === 'object') {
        if (typeName(item) !== 'object') {
          refuse(`expected ${show(item)} to be an object, to look for its properties in ${show(container)}`);
        }
        return Object.keys(item).every((key) => {
          const { has, value } = propertyOf(container, key);
          return has && isSame(value, item[key]);
        });
      }
      return refuse(`expected ${show(container)} to be a string, array, or object to look inside`);
    }

    const methods = {
      equal(expected) {
        const passed = isSame(state.actual, expected);
        const word = state.deep ? 'deeply equal' : 'equal';
        return check(passed, () => `expected ${show(state.actual)} to ${word} ${show(expected)}`, () => `expected ${show(state.actual)} to not ${word} ${show(expected)}`);
      },
      eql(expected) {
        return check(deepEqual(state.actual, expected, refuse), () => `expected ${show(state.actual)} to deeply equal ${show(expected)}`, () => `expected ${show(state.actual)} to not deeply equal ${show(expected)}`);
      },
      include(item) {
        return check(includes(state.actual, item), () => `expected ${show(state.actual)} to include ${show(item)}`, () => `expected ${show(state.actual)} to not include ${show(item)}`);
      },
      property(name, ...expected) {
        const target = state.actual;
        const { has, value } = propertyOf(target, name);
        if (expected.length === 0) {
          return check(has, () => `expected ${show(target)} to have property ${show(name)}`, () => `expected ${show(target)} to not have property ${show(name)}`, { actual: value });
        }
        return check(has && isSame(value, expected[0]), () => `expected ${show(target)} to have property ${show(name)} of ${show(expected[0])}, but got ${show(value)}`, () => `expected ${show(target)} to not have property ${show(name)} of ${show(expected[0])}`, { actual: value });
      },
      a(type) {
        if (typeof type !== 'string') {
          refuse(`expected ${show(type)} to be the name of a type, such as "array"`);
        }
        const wanted = type.toLowerCase();
        return check(typeHolds(typeName(state.actual) === wanted), () => `expected ${show(state.actual)} to be a ${wanted}`, () => `expected ${show(state.actual)} to not be a ${wanted}`);
      },
      above(bound) {
        checkOrdered(bound);
        return check(state.actual > bound, () => `expected ${show(state.actual)} to be above ${show(bound)}`, () => `expected ${show(state.actual)} to be at most ${show(bound)}`);
      },
      below(bound) {
        checkOrdered(bound);
        return check(state.actual < bound, () => `expected ${show(state.actual)} to be below ${show(bound)}`, () => `expected ${show(state.actual)} to be at least ${show(bound)}`);
      },
      least(bound) {
        checkOrdered(bound);
        return check(state.actual >= bound, () => `expected ${show(state.actual)} to be at least ${show(bound)}`, () => `expected ${show(state.actual)} to be below ${show(bound)}`);
      },
      most(bound) {
        checkOrdered(bound);
        return check(state.actual <= bound, () => `expected ${show(state.actual)} to be at most ${show(bound)}`, () => `expected ${show(state.actual)} to be above ${show(bound)}`);
      },
      within(low, high) {
        checkOrdered(low, high);
        return check(state.actual >= low && state.actual <= high, () => `expected ${show(state.actual)} to be within ${show(low)}..${show(high)}`, () => `expected ${show(state.actual)} to not be within ${show(low)}..${show(high)}`);
      },
      closeTo(expected, delta) {
        for (const value of [state.actual, expected, delta]) {
          if (typeof value !== 'number' || Number.isNaN(value)) {
            refuse(`expected ${show(value)} to be a number`);
          }
        }
        return check(Math.abs(state.actual - expected) <= delta, () => `expected ${show(state.actual)} to be within ${show(delta)} of ${show(expected)}`, () => `expected ${show(state.actual)} to not be within ${show(delta)} of ${show(expected)}`);
      },
      match(pattern) {
        if ((!(pattern instanceof RegExp) && typeof pattern !== 'string') || isEmptyPattern(pattern)) {
          refuse(`expected ${show(pattern)} to be a pattern that isn't empty`);
        }
        const regex = new RegExp(pattern);
        return check(regex.test(textOf(state.actual)), () => `expected ${show(state.actual)} to match ${regex}`, () => `expected ${show(state.actual)} to not match ${regex}`);
      },
      string(part) {
        if (typeof state.actual !== 'string') {
          refuse(`expected ${show(state.actual)} to be a string`);
        }
        return check(includes(state.actual, part), () => `expected ${show(state.actual)} to contain ${show(part)}`, () => `expected ${show(state.actual)} to not contain ${show(part)}`);
      },
      lengthOf(count) {
        const size = sizeOf(state.actual);
        if (size === undefined) {
          refuse(`expected ${show(state.actual)} to have a length or size`);
        }
        // As text too, since a variable holds a number as text.
        const wanted = typeof count === 'string' && count.trim() !== '' ? Number(count) : count;
        if (typeof wanted !== 'number' || Number.isNaN(wanted)) {
          refuse(`expected ${show(count)} to be a length`);
        }
        return check(size === wanted, () => `expected ${show(state.actual)} to have a length of ${count} but got ${size}`, () => `expected ${show(state.actual)} to not have a length of ${count}`);
      },
      oneOf(list) {
        if (!Array.isArray(list)) {
          refuse(`expected ${show(list)} to be an array`);
        }
        const passed = list.some((item) => isSame(item, state.actual));
        return check(passed, () => `expected ${show(state.actual)} to be one of ${show(list)}`, () => `expected ${show(state.actual)} to not be one of ${show(list)}`);
      },
      keys(...names) {
        const target = state.actual;
        if (target === null || typeof target !== 'object') {
          refuse(`expected ${show(target)} to be something with keys`);
        }
        const isCollection = target instanceof Map || target instanceof Set;
        let wanted = names.length === 1 && Array.isArray(names[0]) ? names[0] : names;
        if (!isCollection) {
          wanted = (names.length === 1 && typeName(names[0]) === 'object' ? Object.keys(names[0]) : wanted)
            .map((name) => (typeof name === 'string' || typeof name === 'number' ? String(name) : refuse(`expected ${show(name)} to be a key's name`)));
        }
        if (wanted.length === 0) {
          refuse('keys needs at least one key');
        }
        const passed = pairsOff(wanted, isCollection ? target.keys() : Object.keys(target), isSame);
        return check(passed, () => `expected ${show(target)} to have keys ${show(wanted)}`, () => `expected ${show(target)} to not have keys ${show(wanted)}`);
      },
      members(list) {
        for (const value of [state.actual, list]) {
          if (!Array.isArray(value)) {
            refuse(`expected ${show(value)} to be an array`);
          }
        }
        const passed = pairsOff(list, state.actual, isSame);
        return check(passed, () => `expected ${show(state.actual)} to have the same members as ${show(list)}`, () => `expected ${show(state.actual)} to not have the same members as ${show(list)}`);
      },
      instanceOf(constructor) {
        if (typeof constructor !== 'function') {
          refuse(`expected ${show(constructor)} to be a constructor`);
        }
        return check(typeHolds(state.actual instanceof constructor), () => `expected ${show(state.actual)} to be an instance of ${constructor.name}`, () => `expected ${show(state.actual)} to not be an instance of ${constructor.name}`);
      },
      satisfy(predicate) {
        if (typeof predicate !== 'function') {
          refuse(`expected ${show(predicate)} to be a function`);
        }
        const answer = predicate(state.actual);
        if (isPromise(answer)) {
          refuse('satisfy can\'t check a function that returns a promise; await it instead');
        }
        return check(Boolean(answer), () => `expected ${show(state.actual)} to satisfy ${predicate.name || 'the condition'}`, () => `expected ${show(state.actual)} to not satisfy ${predicate.name || 'the condition'}`);
      },
      /// `expected` is an error, its type, or its message, as text it includes or a pattern. After either of the first
      /// two, a second one is what that error must also say; after a message, it's a note for the reader.
      throw(...expected) {
        const { actual } = state;
        if (typeof actual !== 'function') {
          refuse(`expected ${show(actual)} to be a function`);
        }
        const isMessage = (item) => typeof item === 'string' || item instanceof RegExp;
        const wanted = expected.slice(0, isMessage(expected[0]) ? 1 : 2);
        for (const item of wanted) {
          const isUnset = item instanceof RegExp && isEmptyPattern(item);
          if (isUnset || (!isMessage(item) && typeof item !== 'function' && !(item instanceof Error))) {
            refuse(`throw takes an error, its type, or its message, not ${show(item)}`);
          }
        }
        let returned;
        let thrown;
        let didThrow = false;
        try {
          returned = actual();
        } catch (error) {
          didThrow = true;
          thrown = error;
        }
        if (isPromise(returned)) {
          refuse('throw can\'t check a function that returns a promise; await it instead');
        }
        const passed = didThrow && wanted.every((item) => {
          if (item instanceof Error) {
            return thrown === item;
          }
          if (typeof item === 'function') {
            return thrown instanceof item;
          }
          const { message: text = thrown } = Object(thrown);
          return item instanceof RegExp ? new RegExp(item).test(String(text)) : String(text).includes(item);
        });
        const words = () => wanted.map((item) => ` ${show(item)}`).join('') + (didThrow ? `, but it threw ${show(thrown)}` : '');
        return check(passed, () => `expected the function to throw${words()}`, () => `expected the function to not throw${words()}`, { actual: thrown });
      },
    };
    const aliases = {
      equals: 'equal', eq: 'equal', eqls: 'eql', includes: 'include', contain: 'include', contains: 'include', an: 'a',
      gt: 'above', greaterThan: 'above', lt: 'below', lessThan: 'below', gte: 'least', lte: 'most', matches: 'match',
      length: 'lengthOf', key: 'keys', instanceof: 'instanceOf', satisfies: 'satisfy', approximately: 'closeTo', throws: 'throw',
    };

    const properties = {
      ok: () => check(Boolean(state.actual), () => `expected ${show(state.actual)} to be truthy`, () => `expected ${show(state.actual)} to be falsy`),
      true: () => check(isSame(state.actual, true), () => `expected ${show(state.actual)} to be true`, () => `expected ${show(state.actual)} to not be true`),
      false: () => check(isSame(state.actual, false), () => `expected ${show(state.actual)} to be false`, () => `expected ${show(state.actual)} to not be false`),
      null: () => check(state.actual === null, () => `expected ${show(state.actual)} to be null`, () => `expected ${show(state.actual)} to not be null`),
      undefined: () => check(state.actual === undefined, () => `expected ${show(state.actual)} to be undefined`, () => `expected ${show(state.actual)} to not be undefined`),
      NaN: () => check(isSame(state.actual, NaN), () => `expected ${show(state.actual)} to be NaN`, () => `expected ${show(state.actual)} to not be NaN`),
      exist: () => check(state.actual !== null && state.actual !== undefined, () => `expected ${show(state.actual)} to exist`, () => `expected ${show(state.actual)} to not exist`),
      empty: () => check(sizeOf(state.actual) === undefined ? refuse(`expected ${show(state.actual)} to have a length or size`) : sizeOf(state.actual) === 0, () => `expected ${show(state.actual)} to be empty`, () => `expected ${show(state.actual)} to not be empty`),
    };

    const own = extend === undefined ? { methods: {}, properties: {} } : extend(check, refuse);

    return new Proxy({}, {
      get(target, name) {
        if (typeof name === 'symbol' || passThrough.has(name)) {
          return undefined;
        }
        if (chainWords.has(name)) {
          return reading({});
        }
        if (name === 'not') {
          return reading({ negate: true });
        }
        if (name === 'deep' || name === 'own' || name === 'nested') {
          return (name === 'own' && state.nested) || (name === 'nested' && state.own)
            ? refuse('own and nested can\'t be combined') : reading({ [name]: true });
        }
        if (isPromise(state.actual) && !typeAssertions.has(name)) {
          return refuse(notAwaited);
        }
        for (const known of [own.properties, properties]) {
          if (Object.prototype.hasOwnProperty.call(known, name)) {
            return known[name]();
          }
        }
        const method = Object.prototype.hasOwnProperty.call(own.methods, name) ? own.methods[name]
          : methodAssertions.has(name) ? methods[aliases[name] || name] : undefined;
        return method === undefined ? refuseName(name) : refusingOthers(method, name, refuseName);
      },
    });
  }

  /// What `assertion` calls a value it's given.
  const anyValue = 'expect(…)';
  const start = (actual, label) => ({ negate: false, deep: false, own: false, nested: false, actual, label: label === undefined ? '' : `${label}: ` });

  globalThis.rq.expect = (actual, label) => assertion(start(actual, label), anyValue);
  internals.assertion = (actual, label, subject, extend) => assertion(start(actual, label), subject || anyValue, extend);
})(globalThis.__rq);
