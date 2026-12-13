---
title: Diff-driven mutation testing for Ruby
home: true
---

<section class="hero">
  <div class="container">
    <img src="{{ '/assets/logo-light.svg' | relative_url }}" alt="ripr">
    <h1>Find the tests your change is missing.</h1>
    <p>ripr mutates the lines you changed and tells you whether each gap needs a test, another input, or a stronger assertion.</p>

<div markdown="1">
```sh
bundle exec ripr --since origin/main
```
</div>

    <div class="actions">
      <a class="button primary" href="{{ '/getting-started.html' | relative_url }}">Get started</a>
      <a class="button" href="https://github.com/ydah/ripr">View on GitHub</a>
    </div>
  </div>
</section>

<section class="container features">
  <div>
    <h2>Diff-driven</h2>
    <p>Select mutations on lines changed since a Git reference and run only the tests that reach them. Cached results and recorded reach maps keep pull request runs short.</p>
  </div>
  <div>
    <h2>Diagnostic, not just a score</h2>
    <p>Each surviving mutation says why it survived: no test ran it, the inputs never changed its value, or a changed result went unasserted.</p>
  </div>
  <div>
    <h2>Built for real suites</h2>
    <p>Works with Minitest, RSpec, and Rails, including isolated test databases, sharded CI, GitHub annotations, and JSON for coding agents.</p>
  </div>
</section>

<section class="sample">
  <div class="container">
    <h2>A gap you can act on</h2>
    <p>Ages 20 and 10 cannot tell <code>age &gt;= 18</code> from <code>age &gt; 18</code>. ripr shows the operands it saw and suggests one that can.</p>

<div markdown="1">
```text
not infected lib/sample.rb:5:5 "age >= 18" → "age > 18" id=9c572228cf
  observed: [[20,18],[10,18]]
  suggested inputs: [[18,18]]
  No sampled pair had equal operands.
```
</div>

  </div>
</section>
