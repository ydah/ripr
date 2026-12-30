---
title: Mutation operators
---

# Mutation operators

ripr runs the default operators unless you choose others. Select operators with `--operators` or the `operators` key.

```sh
bundle exec ripr --operators full                       # default and extended
bundle exec ripr --operators comparison,return_nil      # only these
bundle exec ripr list operators --operators full        # print the names
```

## Default operators

| Operator | Mutation | Example |
| --- | --- | --- |
| `comparison` | Swaps a comparison with its boundary or opposite: `>=` ↔ `>`, `<=` ↔ `<`, `==` ↔ `!=`. | `a >= b` → `a > b` |
| `arithmetic` | Swaps `+` ↔ `-`, `*` ↔ `/`, and `%` → `*`. | `a + b` → `a - b` |
| `integer_literal` | Replaces an integer with `n + 1`, `n - 1`, and `0`. | `3` → `4`, `2`, `0` |
| `boolean_literal` | Flips `true` and `false`. | `true` → `false` |
| `condition_negation` | Negates the condition of `if`, `unless`, `while`, and `until`. | `if ready?` → `if !(ready?)` |
| `boolean_connector` | Swaps `&&` ↔ <code>&#124;&#124;</code> and `and` ↔ `or` on one line. | `a && b` → <code>a &#124;&#124; b</code> |
| `return_nil` | Makes an expression evaluate to `nil`. | `total` → `(total; nil)` |
| `statement_removal` | Removes a statement. Calls matching `arid_callees` are kept. | `save!` → `nil` |

## Extended operators

`--operators full` adds these to the default set.

| Operator | Mutation | Example |
| --- | --- | --- |
| `string_literal` | Empties a string, or makes an empty string a space. | `"draft"` → `""` |
| `regexp_literal` | Replaces a regexp with one that never matches. | `/\d+/` → `/(?!)/` |
| `collection_literal` | Empties a non-empty array or hash literal. | `[1, 2]` → `[]` |
| `collection_method` | Swaps `first` ↔ `last`. | `items.first` → `items.last` |
| `range_endpoint` | Swaps inclusive and exclusive ranges. | `1..n` → `1...n` |
| `collection_query` | Swaps `select` ↔ `reject`, `min` ↔ `max`, and `any?` ↔ `all?`. | `list.any?` → `list.all?` |
| `collection_none` | Swaps `any?` ↔ `none?`. | `list.any?` → `list.none?` |
| `predicate_method` | Swaps `positive?` ↔ `negative?` and `present?` ↔ `blank?`, and negates `zero?`. | `n.zero?` → `!(n.zero?)` |
| `call_removal` | Drops a call without arguments that tidies or orders its receiver: `strip`, `lstrip`, `rstrip`, `chomp`, `downcase`, `upcase`, `capitalize`, `sort`, `sort_by`, `uniq`, `compact`, `flatten`, `reverse`, `abs`, `round`, `floor`, or `ceil`. | `names.sort` → `names` |
| `fetch_index` | Replaces `fetch` with `[]`, which returns `nil` instead of raising. | `h.fetch(:a)` → `h[:a]` |
| `safe_navigation` | Replaces `&.` with `.`. | `user&.name` → `user.name` |
| `compound_assignment` | Swaps the operator of a compound assignment. | `n += 1` → `n -= 1` |
| `logical_assignment` | Replaces <code>&#124;&#124;=</code> and `&&=` with `=`. | <code>@x &#124;&#124;= y</code> → `@x = y` |
| `case_when` | Makes a `when` condition never match. | `when :a` → `when ->(*) { false }` |
| `case_in` | Makes an `in` pattern never match. | `in Integer` → `in Integer if false` |

When `statement_removal` removes the first assignment of a local variable, the variable is still declared and has the value `nil`. If you delete the line by hand to reproduce the mutation, Ruby raises a `NameError` instead. Replace the value with `nil`.

## Skipped sites

ripr skips sites where a mutation cannot be applied safely, such as patterns that require their original syntax, unsupported singleton receivers, detached heredoc interpolation, and `defined?` operands. `return_nil` also skips a method if your project calls it and every call discards the return value, as in `post.notify_later` on a line of its own. ripr compares methods by name, and a use of the value in your code, views, or tests keeps the mutation. It also skips a method that ends with a call of a method that always raises an exception, or with `exit`, `abort`, or `throw`, because such a call never returns a value. The same applies to a loop without `break` at the end of a method, and to a last expression that is always `nil`, such as `raise ArgumentError unless value` or `puts value`. `statement_removal` skips the first `value = nil` of a variable, which only declares it. List them with their reasons:

```sh
bundle exec ripr list mutants --skipped
```
