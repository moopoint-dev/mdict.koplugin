// Browser APIs used by the exports which esbuild's syntax transform cannot supply.
(function () {
  function define(target, name, value) {
    if (!target[name]) Object.defineProperty(target, name, { value: value, configurable: true, writable: true });
  }

  define(Array.prototype, "at", function (index) {
    var offset = Math.trunc(index) || 0;
    if (offset < 0) offset += this.length;
    if (offset >= 0 && offset < this.length) return this[offset];
  });

  define(Array.prototype, "findLastIndex", function (predicate, thisArg) {
    for (var index = this.length - 1; index >= 0; index--) {
      if (predicate.call(thisArg, this[index], index, this)) return index;
    }
    return -1;
  });

  define(Object, "hasOwn", function (object, property) {
    if (object == null) throw new TypeError("Expected an object");
    return Object.prototype.hasOwnProperty.call(object, property);
  });

  define(Element.prototype, "replaceChildren", function () {
    var replacement = document.createDocumentFragment();
    replacement.append.apply(replacement, arguments);
    this.textContent = "";
    this.appendChild(replacement);
  });
})();
