// Independent reference oracle: a dependency-free port of mweidner037/fugue
// `fugue-simple/src/index.ts` (the `Tree` class + FugueSimple.insertOne/deleteOne).
// Verbatim algorithm; only the collabs plumbing (CPrimitive/sendPrimitive) is
// replaced with plain message passing so we can drive convergence scenarios and
// print ground-truth strings. NOTHING here is copied from the Dart fork.

class Tree {
  constructor() {
    this.root = {
      id: { sender: "", counter: 0 },
      value: null,
      isDeleted: true,
      parent: null,
      side: "R",
      leftChildren: [],
      rightChildren: [],
      size: 0,
    };
    this.nodesByID = new Map();
    this.nodesByID.set("", [this.root]);
  }

  addNode(id, value, parent, side) {
    const node = {
      id, value, isDeleted: false, parent, side,
      leftChildren: [], rightChildren: [], size: 0,
    };
    let bySender = this.nodesByID.get(id.sender);
    if (bySender === undefined) { bySender = []; this.nodesByID.set(id.sender, bySender); }
    bySender.push(node);
    this.insertIntoSiblings(node);
    this.updateSize(node, 1);
  }

  insertIntoSiblings(node) {
    // ascending lexicographic order by id.sender (BOTH sides, same direction)
    const parent = node.parent;
    const siblings = node.side === "L" ? parent.leftChildren : parent.rightChildren;
    let i = 0;
    for (; i < siblings.length; i++) {
      if (!(node.id.sender > siblings[i].id.sender)) break;
    }
    siblings.splice(i, 0, node);
  }

  updateSize(node, delta) {
    for (let anc = node; anc !== null; anc = anc.parent) anc.size += delta;
  }

  getByID(id) {
    const bySender = this.nodesByID.get(id.sender);
    if (bySender !== undefined) {
      const node = bySender[id.counter];
      if (node !== undefined) return node;
    }
    throw new Error("Unknown ID: " + JSON.stringify(id));
  }

  getByIndex(node, index) {
    if (index < 0 || index >= node.size) throw new Error("Index out of range: " + index);
    let remaining = index;
    recurse: while (true) {
      for (const child of node.leftChildren) {
        if (remaining < child.size) { node = child; continue recurse; }
        remaining -= child.size;
      }
      if (!node.isDeleted) { if (remaining === 0) return node; remaining--; }
      for (const child of node.rightChildren) {
        if (remaining < child.size) { node = child; continue recurse; }
        remaining -= child.size;
      }
      throw new Error("Index in range but not found");
    }
  }

  leftmostDescendant(node) {
    let desc = node;
    for (; desc.leftChildren.length !== 0; desc = desc.leftChildren[0]) {}
    return desc;
  }

  *traverse(node) {
    let current = node;
    const stack = [{ side: "L", childIndex: 0 }];
    while (true) {
      const top = stack[stack.length - 1];
      const children = top.side === "L" ? current.leftChildren : current.rightChildren;
      if (top.childIndex === children.length) {
        if (top.side === "L") {
          if (!current.isDeleted) yield current.value;
          top.side = "R"; top.childIndex = 0;
        } else {
          if (current.parent === null) return;
          current = current.parent; stack.pop();
        }
      } else {
        const child = children[top.childIndex];
        top.childIndex++;
        if (child.size > 0) { current = child; stack.push({ side: "L", childIndex: 0 }); }
      }
    }
  }
}

// A replica: owns a tree + counter. genInsert/genDelete mirror FugueSimple's
// insertOne/deleteOne (generate message AND apply locally), apply() = receive.
class Replica {
  constructor(sender) { this.sender = sender; this.counter = 0; this.tree = new Tree(); }

  genInsert(index, value) {
    const id = { sender: this.sender, counter: this.counter++ };
    const leftOrigin = index === 0 ? this.tree.root : this.tree.getByIndex(this.tree.root, index - 1);
    let msg;
    if (leftOrigin.rightChildren.length === 0) {
      msg = { type: "insert", id, value, parent: leftOrigin.id, side: "R" };
    } else {
      const rightOrigin = this.tree.leftmostDescendant(leftOrigin.rightChildren[0]);
      msg = { type: "insert", id, value, parent: rightOrigin.id, side: "L" };
    }
    this.apply(msg);
    return msg;
  }

  // Generate a run of chars typed FORWARD starting at index (a,b,c => index,index+1,...)
  genForward(index, str) {
    const msgs = [];
    for (let i = 0; i < str.length; i++) msgs.push(this.genInsert(index + i, str[i]));
    return msgs;
  }

  // Generate a run typed BACKWARD: each char inserted at the same anchor index,
  // so they end up in normal reading order but were typed right-to-left.
  // Typing "abc" backward => insert 'c'@index, 'b'@index, 'a'@index => "abc".
  genBackward(index, str) {
    const msgs = [];
    for (let i = str.length - 1; i >= 0; i--) msgs.push(this.genInsert(index, str[i]));
    return msgs;
  }

  genDelete(index, count = 1) {
    const msgs = [];
    for (let i = 0; i < count; i++) {
      const node = this.tree.getByIndex(this.tree.root, index);
      const msg = { type: "delete", id: node.id };
      this.apply(msg);
      msgs.push(msg);
    }
    return msgs;
  }

  apply(msg) {
    if (msg.type === "insert") {
      // idempotent guard for repeated delivery
      const bySender = this.tree.nodesByID.get(msg.id.sender);
      if (bySender && bySender[msg.id.counter] !== undefined) return;
      this.tree.addNode(msg.id, msg.value, this.tree.getByID(msg.parent), msg.side);
    } else {
      const node = this.tree.getByID(msg.id);
      if (!node.isDeleted) { node.value = null; node.isDeleted = true; this.tree.updateSize(node, -1); }
    }
  }

  value() { return [...this.tree.traverse(this.tree.root)].join(""); }
}

module.exports = { Tree, Replica };
