"""Build the same offline entry points into the app and CLI."""
from pathlib import Path

print('enum OperationsScript {')
for name in ['automation', 'lifecycle', 'development', 'migration']:
    code = Path('Sources/' + name + '.py').read_text()
    if name == 'automation':
        definitions, marker, _ = code.partition("if __name__ == '__main__':")
        assert marker
        continue
    if name == 'lifecycle':
        code = definitions + code
    print('    static let ' + name + ' = ##"""\n' + code + '\n"""##')
print('}')
