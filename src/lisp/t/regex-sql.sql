-- Compare psql -X -At -f output against a C PostgreSQL cluster using C collation.
SELECT 'abc' ~ '^a.c$', 'abc' !~ 'z', 'ABC' ~* 'abc', 'ABC' !~* 'abc';
SELECT 'ABC' ~* '(?c)abc', 'é' ~ '[[:alpha:]]', '🦉' ~ '^.$';
SELECT 'abababx' ~ '^(ab){2,3}x$', 'A19' ~* '^[a-z][[:digit:]]+$',
       'b' ~ '(a|aa)*b', 'abc' !~ '^(z|q)+$';
SELECT NULL::text ~ '[', 'a' !~* NULL::text;
SELECT substring('abc' FROM '(b)'), substring('abc', 2), substring('abc' FOR 2);
SELECT substring('ab' FROM '(a|ab)'), substring('ab' FROM '(a.*?)'),
       substring('ab' FROM '(x)?a') IS NULL, substring('abc' FROM 'a(?=b)');
SELECT substring('xaaaa', 'a+?'), substring('xaaaa', 'a+'),
       substring('xaaaa', '^(x[a-z]+)$'), substring('xabbb', 'a.*z|b'),
       substring('xaaab', '^x(a+?)b$'), substring('abc', '^(a)(bc)$');
SELECT substring('a aa a_a', '\m(a+)\M'), 'ab!' ~ '\yab\y',
       'aabab' ~ '\Yab\Y';
SELECT substring('aaaa', 'a*(a+)'), substring('aaaa', 'a*?(a+)'),
       substring('aaaab', '(a|aa)+b'), substring('a', '(x)?a') IS NULL,
       substring('a', '()?a') = '', substring('a', '(x)|a') IS NULL;
SELECT substring('', '((){1,1}?)*') = '', substring('', '(?:((){1,1}?){2}?)*') = '',
       substring('', '(?:(?:(){0,2}?){1,1}?)*') IS NULL;
SELECT substring('xabbb', 'a(?=b+)'), substring('xaaab', '(?<=a+)(b)'),
       substring('xab', '(?<=a(?=b))b'), substring('a', '(?=(a))a'),
       'ab' ~ 'a(?!b)', 'abc' ~ '(?<!x)b(?=c)';
SELECT substring('aaaa', 'b*?(a{1,2})\1*?(?:a|$)'),
       substring('abc abc', '^(abc) \1$'), substring('abababx', '^(ab+)\1{2}x$'),
       'xxaa' ~ '((?<=x+)a)\1', 'AABBaabb' ~* '^([a-z]+)\1$',
       substring('aaaa', 'a*?(a+)\1a*');
SELECT substring('ba', '(?<!b)(.*?)a*?\1(?=a*$)') IS NULL;
SELECT substring('abab-ab', '^(ab)\1-\1$'),
       substring('aaaaab', '^(a+)\1{2}\1{0,2}b$'),
       'Aa AA aa' ~* '^([a-z]+) +\1 +\1$';
SELECT substring('aa', '(?x) a (?#ignored) { 2 } $'),
       'a#b' ~ '(?x)a\#b', 'abc!' ~ '(?x)[[:<:]]abc[[:>:]]',
       substring('aa  aa', '(?x) ^ ( a+ ) [ ]+ \1 $'),
       'a0' ~ '^[\D]+[^\D]$', 'abc' ~ '^[[.a.]-[.c.]]+$';
SELECT substring('aaaa', '(?b)^\(a\{2\}\)\1$'),
       'a|b' ~ '(?b)^a|b$', 'aa' ~ '(?bx) ^ a \{ 2 \} $',
       substring('x a x', '(?b)\<a\>'), substring('a)))', '(?e)a)+');
SELECT substring('zABC', '[\101-\103]+'), substring(' 0', '\400$'),
       'A' ~* '^\101$', 'a b' ~ 'a[[.space.]]b',
       'x9' ~ '^x[[=nine=]]$';
SELECT substring('aaabbaaa', '^(a+)(b)\2\1$'),
       'abccba' ~ '(a)(b)(c)\3\2\1',
       'aaabbaaa' ~ '(?b)^\(a*\)\(b\)\2\1$',
       substring('aa', '()()()()()()()()()(a)\10') = '';
SELECT substring('aaabbbbaaa', '^(a+)(b+)\2\1$'),
       substring('aaa-bbbb', '(a+)\1-(b+)\2'),
       'aaaaaa' ~ '(a+)(a+)(a+)\3\2\1',
       'ABC DEF-def abc' ~* '([a-z]+) ([a-z]+)-\2 \1';
SELECT substring('bb', '(a)?(b+)\2') IS NULL,
       substring('bb', '(a*)?(b+)\2') = '',
       'bb' ~ '(a)?(b+)\2', 'bb' ~ '(a)?(b+)\2\1*',
       substring('aaaa', '(a|aa)*\1'), substring('aaaa', '(a|aa)+?\1'),
       substring('ababab', '^(ab)*\1$');
SELECT substring('aabaa', '^((a+)b)\2$'),
       'abba' ~ '^((a)(b))\3\2$',
       substring('bb', '^((a))?(b+)\3$') IS NULL,
       'bb' ~ '^((a))?(b+)\3$';
SELECT substring('aaabbbbaaa', '^((a+)(b+))\3\2$'),
       'aaaa' ~ '^((a+)(a+))\2$', 'aaaaa' ~ '^((a+)(a+))\2$';
SELECT substring('bbbb', '^((a+)|(b+))\3$'),
       'aaaa' ~ '^((a+)|(a+))\3$', 'aaaa' ~ '^((a+)|(a+))\2$';
SELECT 'bbbb' ~ '^(?:(a+)|(b+))\2$',
       substring('bbbb', '^(?:(a+)|(b+))\2$') IS NULL;
SELECT 'a' ~ '($()|^)\2', substring('a', '($()|^)\2') IS NULL;
SELECT substring('aaaa', '(a+)\1|(b+)\2'),
       'bbbb' ~ '(a+)\1|(b+)\2',
       substring('aaaa', 'a+|(a+)\1') IS NULL,
       substring('aaaa', '(a+)\1|a+');
SELECT 'aa' ~ '$(a*)$|a(a*){0}\2*?', substring('aa', '$(a*)$|a(a*){0}\2*?') IS NULL;
SELECT 'axa' ~ '(a+)(?:x|\1)a*', substring('aba', '(a+)(?:b+\1|c+)a*'),
       substring('aa', '(a)?(?:$|\1?)a?'), substring('b', '(a)?(?:$|\1?)a?') IS NULL;
SELECT substring('ababa', '^((a)?b){2}\2$'), 'abba' ~ '^((a)?b){2}\2$',
       substring('aaaba', '^((a)+b)\2$'), substring('aaaa', '^((a)*)+\2$');
SELECT substring('abaaba aab', '^((a+b){2,3}a) \2$'),
       substring('babab ba', '^((ba+){2,3}b) \2$'),
       'bbaba ab' ~ '^((a*b){2,3}a) \2$';
SELECT substring('aaba', '((a+)+b)\2'), substring('aaabaa', '((a+){2,3}b)\2'),
       substring('aaabaa', '((a+?){2,3}b)\2');
SELECT substring('b', '^((a*)*b)\2$'), substring('b', '^((a*?)*b)\2$') IS NULL,
       substring('aaaba', '((a+)*b)\2'), substring('aaabaa', '((a+){0,3}b)\2');
SELECT 'ababab' ~ '^(a)(?:(b)\1)+\2$', 'ababaa' ~ '^(a)(?:(b)\1)+\2$',
       substring('aabbbb', '^((.)\2)+\1$'), substring('bbaa', '^((.)\2)+\2$') IS NULL;
SELECT 'abbabbabb' ~ '^(a)(?:(b+)\1)+\2$', 'abbabbab' ~ '^(a)(?:(b+)\1)+\2$',
       substring('aaaaa', '^((a+)\2)+\2$'), substring('aa', '((a+)\2)?b') IS NULL;
SELECT substring('aaaaaa', '((a+)a*\2)+\2'), substring('aaaaaa', '((a+)a*?\2)+\2'),
       substring('aaaaaa', '((a+?)a*\2)+\2'), substring('aaaaaa', '((a+)(a*)\2)+\3');
SELECT substring('baaa', '^((a)\2|b){1,2}\2$'), 'aaba' ~ '^((a)\2|b){1,2}\2$',
       'aaa' ~ '^(aa|(a)\2){1,2}\2$', 'baaa' ~ '^(?:(a)\1|b){1,2}\1$';
SELECT substring('baaa', '^((a+)\2|b+){1,2}\2$'), 'aaba' ~ '^((a+)\2|b+){1,2}\2$',
       substring('aaaaaa', '((a+)a*\2|b+)+\2'), 'baaa' ~ '^(?:(a+)\1|b+){1,2}\1$';
SELECT substring('', '^((a*)\2|b)*\2$') IS NULL,
       substring('', '^((a*)\2|b){2}\2$') IS NULL,
       substring('aaaaa', '^((a*)\2|b*)+\2$'),
       'bb' ~ '^(?:(a*)\1|b*){2}$';
SELECT 'bb' ~ '^((a*)\2)*(?:\1b+){2}$', 'b' ~ '^((a*)\2)*(?:\1b+){2}$';
SELECT substring('abaa', '^(a+)(?:(b)?\1)+$'), substring('aaaa', '^((a)?\2)*$'),
       'ababa' ~ '^(a+)(?:(b)?\1)+\2$', substring('aaaaa', '((a*)?a*\2)+\2');
SELECT substring('aabaab', '^((a)?\2?b)+$'), 'b' ~ '^((a)?\2?b)+$',
       substring('aaabaaab', '^((a+)\2{0,2}?b)+$'), 'bb' ~ '^((a*)\2*b)+$';
SELECT substring('aabab', '^((a)(?:\2b)+)+$'), substring('aabab', '^((a)((?:\2b)+))+$'),
       substring('aabccbc', '^((.)(?:\2b)+)+\2$'), 'aabccba' ~ '^((.)(?:\2b)+)+\2$';
SELECT 'aabdcad' ~ '^(a)(?:(?:\1b|c\1)d)+$',
       substring('ababb', '^((a)(?:(b)\2|b\2)b)+\3$'),
       'ababb' ~ '^((a)(?:b\2|(b)\2)b)+\3$';
SELECT substring('abacac', '^((a)(?:(b)\2)?c)+$'),
       'abacacb' ~ '^((a)(?:(b)\2)?c)+\3$',
       substring('acabacb', '^((a)(?:(b)\2)??c)+\3$'),
       'ababb' ~ '^(a)(?:(b)\1)?b+\2$';
SELECT substring('aabaab', '^((a+)*\2b)+$'), substring('aaab', '^((a+)*?\2b)+$'),
       substring('aabaab', '^(((a+))*\3b)+$'), 'b' ~ '^((a+)*\2b)+$';
SELECT substring('aaaa', '^((a+)\2|b+)\1$'),
       substring('bbbbbb', '^((a)\2|bbb)\1$'),
       'aaab' ~ '^((a+)\2|b+)\1$';
SELECT substring('aaaa', '(?:((a)+\2){1,2}\2)'),
       substring('aaaba', '^(?:(a+)\1b)(a*)$'),
       'aaaba' ~ '^(?:(a+?)\1b)(a*)$';
SELECT substring('aaaa', '^(a)(?:\1|b)(a*)\2$'),
       substring('aaaa', '^(?:(a+)\1|b+)(a*)\2$'),
       'bb' ~ '^(?:(a+)\1|b+)\1$',
       'a' ~ '(a*)(?:^|(\1))\2',
       'a' ~ '(a*)(^|(\1))\3';
SELECT 'b' ~ '^(a)$|^b(?:\1c)?$', 'b' ~ '^(a)$|^b(?:\1c)+$',
       'bddd' ~ '^(a)$|^b(?:\1c|d)+$',
       substring('bddd', '^(a)$|^b(?:\1c|d)+$');
SELECT substring('aaaa', '^a*?a*(a+)\1$'),
       substring('aaaa', '^a*a*?(a+)\1$'),
       substring('aaaa', '^(?:(a+)\1a*?a*)+$');
SELECT substring('aaaa', '^(?:a*?a*)(a+)\1$'),
       substring('aaaa', '^a*(?:a*?a*)(a+)\1$'),
       substring('aaaa', '^(?:a*?a*)+(a+)\1$');
SELECT substring('aaaa', '^(a*?a*(a+))\2$'),
       substring('aaaa', '^(a*(?:a*?a*)(a+))\2$'),
       'aaaa' ~ '^(a*?a*(a+))\2\1$';
SELECT substring('aaaa', '(a*)(?:^|(\1))\2|b{70,80}'),
       substring('bbbbbb', '(a*)(^|(\1))\3|b{70,80}'),
       'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' ~ '(a*)(?:^|(\1))\2|b{70,80}',
       substring('', '(a*)(?:^|(\1))\2|b{70,80}');
SELECT substring('bbab', '(?:(a)?b){0,3}'),
       substring('abb', '(?:(a)?b){0,3}'),
       substring('bbab', '(?:(a)?b){1,3}?');
SELECT 'bb' ~ '^(?:(a?)|b){0}(b)\2$',
       'bb' ~ '^(?:(a?)|b){0}(b)\1\2$',
       substring('bb', '^(?:(a?)|b){0}(b)\2$'),
       'bb' ~ '^(?:(a?)|b){0}(b)\1{0}\2$';
SELECT 'aa' ~ '^(a)(?:\1b){0}\1$',
       'abb' ~ '^(a)(?:(b*)\1){0}(b)\3$',
       'abb' ~ '^(a)(?:(b*)\1){0}(b)\2\3$';
SELECT 'a' ~ '^(?:\1){0}(a)$';
SELECT '' ~ '^(?:(?:(){1,1}?))*\1$',
       '' ~ '^(?:(?:(){1,1}?))*?\1$',
       substring('', '^(?:(?:(){1,1}?)){0,3}\1$'),
       substring('', '^(?:((?:){1,1}?))*$') IS NULL,
       substring('', '^((?:(?:){1,1}?))*b*$') IS NULL,
       substring('', '^(?:(?:(){0,1}){1,1}?)*b*$') IS NULL,
       'b' ~ '^((?:(?:(){0,1}){1,1}?)*)b\2$';
SELECT '' ~ '^((?:){1,1}?)*\1$',
       '' ~ '^((?:){1,1}?)?\1$',
       'bb' ~ '^((?:){1,1}?){0}(b)\2$',
       substring('', '^((){1,1}?)*\1$');
SELECT substring('', '^((){1,1}?())*$') IS NULL,
       '' ~ '^((){1,1}?())*\1$',
       '' ~ '^((){1,1}?())??\2$';
SELECT substring('', '^(()(){1,1}?)*$') IS NULL,
       '' ~ '^(()(){1,1}?)*\2\3$',
       '' ~ '^(()(){1,1}?)??\2\3$';
SELECT substring('', '^((?:(){1,1}?)())*$') IS NULL,
       '' ~ '^(()(?:(){1,1}?)())*\2\3\4$',
       '' ~ '^((?:(){1,1}?)())??\2\3$';
SELECT substring('', '^((?:(){1,1}?)(?:(){1,1}?))*$') IS NULL,
       '' ~ '^((?:(){1,1}?)()(?:(){1,1}?))*\2\3\4$',
       '' ~ '^(()(?:(){1,1}?)(){1,1}?)??\2\3\4$';
SELECT substring('', '^(()(){1,1}?())*$') IS NULL,
       '' ~ '^(()(){1,1}?())*\2\3\4$',
       '' ~ '^(()(){1,1}?(?:(){1,1}?))??\3$';
SELECT '' ~ '^(a{0}(){1,1}?)*\1\2$',
       substring('', '^(a{0}(){1,1}?b{0})*$') IS NULL,
       '' ~ '^((?:)(){1,1}?a{0})*\2$';
SELECT '' ~ '^([ab]{0}(){1,1}?)*\1\2$',
       '' ~ '^((?:ab|c+){0}(){1,1}?)*\1\2$',
       substring('', '^([ab]{0}(){1,1}?(?:d[ae]?){0})*$') IS NULL,
       substring('b', '^((?:a*?|b{2}){0,0}?()(){1,1}?)*b*$') IS NULL,
       'b' ~ '^((?:a*?|b{2}){0,0}?()(){1,1}?)*b\1$';
SELECT '' ~ '^((a){0}(){1,1}?)*\1\3$',
       '' ~ '^((a){0}(){1,1}?)*\2$',
       substring('b', '^((a+){0,0}?(){1,1}?)*b\3$') IS NULL;
SELECT 'b' ~ '^b((?:^){0}(){1,1}?)*\1\2$',
       'b' ~ '^b((?:(?=a)){0,0}?(){1,1}?)*\2$',
       substring('b', '^b((?:(?=a)){0}(){1,1}?a{0})*$') IS NULL;
SELECT 'b' ~ '^b((?:(?=ab)){0}(){1,1}?)*\2$',
       'bcd' ~ '^b((?:(?=ab)){0}(){1,1}?)*\2(?=cd)cd$',
       'bd' ~ '^b((?:(?=ab)){0}(){1,1}?)*\2(?=cd)cd$';
SELECT 'a' ~ '^(a)((?:\1a){0}(){1,1}?)*\3$',
       'a' ~ '^(a)((?:\1a){0}(){1,1}?)*?\3$',
       substring('a', '^(a)((?:\1a){0}(){1,1}?)*\3$');
SELECT 'a' ~ '^((?=a)(){1,1}?)*a\2$',
       'b' ~ '^((?=a)(){1,1}?)*b\2$',
       substring('a', '^((?=a)(){1,1}?)*a$');
SELECT '' ~ '^()(\1(){1,1}?)*\3$',
       '' ~ '^()(\1(){1,1}?\1)*\3$',
       '' ~ '^(){0}(\1(){1,1}?)*\3$';
SELECT '' ~ '^()(\1{2}(){1,1}?)*\3$',
       '' ~ '^()(\1{2}(){1,1}?\1{3})*\3$',
       '' ~ '^(){0}(\1{2}(){1,1}?)*\3$';
SELECT '' ~ '^()(\1{1,3}(){1,1}?)*\3$',
       '' ~ '^()(\1{1,3}(){1,1}?\1{1,3})*\3$',
       '' ~ '^(){0}(\1{0,3}(){1,1}?)*\3$';
SELECT '' ~ '^()(\1{1,3}?(){1,1}?)*\3$',
       '' ~ '^()((){1,1}?\1{1,3}?)*\3$',
       '' ~ '^()((?:(){1,1}?)\1{1,3}\1{1,3}?)*\3$';
SELECT '' ~ '^()((){1,1}?\1{1,1}?)*\3$',
       '' ~ '^()(\1{2,2}?(){1,1}?)*\3$',
       '' ~ '^(){0}(\1{2,2}?(){1,1}?)*\3$';
SELECT '' ~ '^()((\1)(){1,1}?)*\3\4$',
       '' ~ '^()((\1{1,1}?)(){1,1}?)*\3\4$',
       '' ~ '^(){0}((\1)(){1,1}?)*\3\4$';
SELECT '' ~ '^()((\1)\3(){1,1}?)*\4$',
       '' ~ '^()((\1)(\3)\4(){1,1}?)*\5$',
       '' ~ '^(){0}((\1)\3(){1,1}?)*\4$';
SELECT 'aaabaab' ~ '^(a)((\1)\3b)+$',
       'aaabaab' ~ '^(a)((\1)\3b)+?$',
       substring('ababababx', '^(ab)((\1)(\3)\4)x$');
SELECT substring('abcdabcdabcdxabcdabcdabcdx', '^(abcd)((\1)\3{1,2}x)+$'),
       'abcdabcdx' ~ '^(abcd)((\1)\3{1,2}x)+$',
       'abcdabcdxabcdabcdx' ~ '^(abcd)((\1)\3{0,2}x)+$';
SELECT substring('aaabdddddddddddddddd', '^(a)((\1)\3{1,2}b)+c?(d{8})\4$'),
       'aaabcdddddddddddddddd' ~ '^(a)((\1)\3{1,2}b)+?c?(d{8})\4$',
       'aaabdddddddd' ~ '^(a)((\1)\3{1,2}b)+c?(d{8})\4$';
SELECT substring('aaaabddddddddddddddddaabdddddddddddddddd',
                 '^(a)((\1)\3{1,2}b)+?c?(d{8})\4'),
       'aaabddddddddddddddddxyz' ~ '^(a)((\1)\3{1,2}b)+?c?(d{8})\4';
SELECT substring('aaabaabaabxxxx', '^(a)((\1)\3{1,2}b){1,2}'),
       substring('aaabaabaabxxxx', '^(a)((\1)\3{1,2}b){1,2}?'),
       'aaabaab' ~ '^(a)((\1)\3{1,2}b){1,2}$';
SELECT substring('aaabbaabxxxx', '^(a)((\1)\3b{1,2}){1,2}'),
       substring('aaabbaabxxxx', '^(a)((\1)\3b{1,2}){1,2}?'),
       'aaabbaab' ~ '^(a)((\1)\3(?:b|bb)){1,2}$';
SELECT substring('aaabaacxxxx', '^(a)((\1)\3b|\1c){1,2}'),
       'aaabac' ~ '^(a)((\1)\3b|\1c){1,2}$',
       'aaabac' ~ '^(a)((\1)\3b|\1c){1,2}?$';
SELECT substring('aaabaabaabaabdddddddddddddddd', '^(a)(((\1)\4b{1,2})+?c?(d{8})\5)$'),
       'aaabaabaabaabcdddddddddddddddd' ~ '^(a)(((\1)\4b{1,2})+?c?(d{8})\5)$',
       'aaabaabaabaabdddddddd' ~ '^(a)(((\1)\4b{1,2})+?c?(d{8})\5)$';
SELECT 'bbbbc' ~ '^()((\1)\3b?)+c$',
       substring('c', '^()((\1)\3b?){2,3}?c$'),
       'bbc' ~ '^()((\1)\3b?){1,2}?c$';
SELECT substring('aaabbaabbc', '^(a)(((\1)\4b{1,2}?){1,2}?c)$'),
       'bbbbc' ~ '^()((\1)\3b{0,2}?){1,2}?c$',
       'bbbbbc' ~ '^()((\1)\3b{0,2}?){1,2}?c$';
SELECT 'aaabbaabbc
x' ~ '(?n)^(a)(((\1)\4b{1,2}?){1,2}?c)$',
       'aaabbaabbc
x' ~ '(?n)^(a)(((\1)\4b{1,2}?){1,2}?c)\Z',
       substring('aaabbaabbc', '^(a)(((\1)\4b{1,2}?){1,2}?c)\Z');
SELECT substring('aaabbaabbc', '^(a)(((\1)\4b{1,2}?){1,2}?c)\Z|b+'),
       substring('aaaa', '^a+|^(a+)\1$') IS NULL,
       substring('aaaa', '^(a+)\1$|^a+'),
       substring('aaabbaabbc', 'a+|^(a)(((\1)\4b{1,2}?){1,2}?c)\Z');
SELECT substring('aaabbaabbc', '^(a)(((\1)\4b{1,2}?){1,2}?c\Z)'),
       'aaabbaabbcx' ~ '^(a)(((\1)\4b{1,2}?){1,2}?c(?:\Z)?)',
       'aaabbaabbcx' ~ '^(a)(((\1)\4b{1,2}?){1,2}?c(?:\Z){1})';
-- Test quantified backref within a larger expression
select 'abc abc abc' ~ '^(\w+)( \1)+$' as t;
select 'abc abd abc' ~ '^(\w+)( \1)+$' as f;
select 'abc abc abd' ~ '^(\w+)( \1)+$' as f;
select 'abc abc abc' ~ '^(.+)( \1)+$' as t;
select 'abc abd abc' ~ '^(.+)( \1)+$' as f;
select 'abc abc abd' ~ '^(.+)( \1)+$' as f;

SELECT substring('abc  abc   abc', '^(.+)( +\1)+$'),
       'abc  abc   abc' ~ '^(\w+)( +\1)+$',
       'abc   abd' ~ '^(\w+)( +\1)+$';
SELECT substring('abcabc  abc', '^(.+)( *\1)+$'),
       'abcabc  abd' ~ '^(\w+)( *\1)+$',
       'aaaa' ~ '^(a+)(?:b?\1){3}$',
       'bb' ~ '^(a*)(b*\1)+$';
SELECT substring('bbbb', '^(a*)(b*\1)+$') = '',
       '' ~ '^(a*)(b*\1)+$', 'aaaa' ~ '^(a*)(b*\1)+$',
       '' ~ '^(a*)(b*\1){2}$';
SELECT substring('a--a-a', '^(a+)((?=-)-+\1)+$'),
       'a--a-a' ~ '^(a+)(\y-\y\1)+$',
       'aaa' ~ '^(a+)((?<=a)\1){2}$';
SELECT substring('aa[aa][aa]', '^(a+)(\[\1\])+$'),
       'a[a][b]' ~ '^(a+)(\[\1\])+$',
       'cc' ~ '^(a*)(b*\1c){2}$';
SELECT substring('aababb', '^(a+)(\1b+){2}$'),
       'abacbbacc' ~ '^(a+)(b*\1(?=c)c+){2}$',
       'bb' ~ '^(a*)(b*\1b*)+$';
SELECT substring('abacabaca', '^(a+)(b\1c\1)+$'),
       'abacabacb' ~ '^(a+)(b\1c\1)+$',
       'abcbdacbdda' ~ '^(a+)(b)(?:c\2d+\1){1,2}$';
SELECT substring('bcbcbc', '^(a*)(b\1c\1)+$') = '',
       'bb' ~ '^(a*)(b)(?:\1\2){2}$',
       '' ~ '^(a*)(?:\1b*\1)+$';
SELECT 'b' ~ '^(a*)(?:b*\1){2}$',
       '' ~ '^(a*)(?:b*\1){2}$',
       'bb' ~ '^()(?:(?:bb)?\1){2}$',
       '' ~ '^()(\1\1){2}$';
SELECT substring('abaacbaac', '^(a+)(b\1{2}c){2}$'),
       'abaacbaab' ~ '^(a+)(b\1{2}c){2}$',
       'bcbc' ~ '^(a*)(b\1{2}c)+$';
SELECT substring('abacbaaac', '^(a+)(b\1{1,3}c){2}$'),
       'abcbc' ~ '^(a+)(b\1*c){2}$',
       'bcbc' ~ '^(a*)(b\1{0,2}c)+$';
SELECT '' ~ 'a*(a*)(\1{0}a*\1{0}a*){2,3}?\1',
       substring('aab', 'a*?(a?b)(a*\1{0}[ab]{0,2}\1{0}){2,3}?$'),
       substring('abbab', '(?w)(a*)b(b)a?(?:(?:a|)\2{0}(?:a|)\2{0}){2}\1');
SELECT 'abbb' ~ '^(a)(?:\1{0}b)+$',
       'aa' ~ '^(a)(?:(?=b)\1{0}b)+$',
       'c' ~ '(a)(?:\1{0}b)+|c';
SELECT substring('aaab', '^(a+)(?:\1{0}a)+b$'),
       substring('c', '(a)(?:\1{0}b)+|c') IS NULL,
       substring('abbb', '^(a)(?:(?=b)\1{0}b)+$');
SELECT 'b' ~ '(a)|b\1?', 'b' ~ '(a)|b\1{0}',
       'bbb' ~ '(a)|b(b)\1|(b+)\3',
       substring('bb', '(a)|b(b)\1|(b+)\3') IS NULL;
SELECT substring('abaca', '^(a+)(b\1|c\1)+$'),
       'abaccaa' ~ '^(a+)(?:b*\1|c+\1){2}$',
       'abaca' ~ '^(a+)(b\1{1,2}|c\1{1,2}){2}$';
SELECT 'a' ~ '^(a)(?:^\1?|$\1?){1}$',
       substring('abad', '^(a)(?:b\1|c\1){1}d$'), 'aa' ~ '^(a)(?:^\1?|$\1?){1}$';
SELECT substring('aabac', '^(a+)(\1b|\1c)+$'),
       'aabaaca' ~ '^(a+)(\1b\1|\1c\1)+$',
       'abbcabda' ~ '^(a+)(b)(?:\2c\1|\2d\1){2}$';
SELECT substring('ab', '^(.){2}$'),
       substring('abcabc', '^(?:a(b)c){2}$'),
       substring('acacd', '^(?:a(b){0}c){2}(d)$') IS NULL,
       'acacd' ~ '^(?:a(b){0}c){2}(d)$';
SELECT substring('ab', '(?b)^\(.\)\{2\}$'),
       '(ab){2}+?' ~ '(?b)^(ab){2}+?$',
       substring('c', '(?b)^\(ab\)\{0\}c$') IS NULL;
SELECT substring('abab', '(?x) ^ ( a b ) { 2 } $ # trailing'),
       'ab' ~ '(?bx) ^ \( a b \) \{ 1 \} $',
       'a# b' ~ '(?x) ^ a\#\ b \Z # trailing';
SELECT substring('abab', '^(a(?#inside)b)(?#before bound){2}$(?#after)'),
       'abab' ~ '\A(?#inside)(ab){2}\Z(?#trailing';
SELECT substring('aB', '(?i)^([A-Z]){2}$'),
       'az' ~ '^[az]{2}$', 'ab' ~ '^[az]{2}$',
       substring('yz', '(?b)^\([x-z]\)\{2\}$');
SELECT substring('23', '^([[:digit:]]){2}$'),
       'aB' ~ '(?i)^[[:upper:]]{2}$',
       'aB' ~ '^[[:upper:]]{2}$';
SELECT substring('7f', '(?i)^([[:digit:]A-F_]){2}$'),
       'aF9X' ~ '^(?:[[:lower:]0-9][A-F_X]){2}$',
       'z' ~ '^[^[:digit:]A-F_]$';
SELECT substring('B_', '^([\x41-\x43_]){2}$'),
       'za' ~ '^[[=a=]z]{2}$',
       ']-' ~ '^[]a-]{2}$';
SELECT substring('2F', '^([\dA-F_]){2}$'),
       '🦉é' ~ '^[\D_]{2}$',
       '23' ~ '^[^\D]{2}$';
SELECT substring('bbbbbbbbbbbbbbbbbbbbbbbbbc', '^((?:a|b){0,25})c$'),
       'abbbbbbbbbbbbbbbbbbbbbbbbbc' ~ '^((?:a|b){0,25})c$';
SELECT length(substring('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbc', '^((?:a|b){0,48})c$'));
SELECT length(substring('hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhc', '^((?:[a-d]|[c-h]|i){0,48})c$'));
SELECT 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabb' ~ '^a{80}b+$',
       'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc' ~ '^(?:a{80}b|)*c$', 'z' ~ '^a{80}b+$';
SELECT length(substring('qzaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc', 'z(a{80,90})bc')),
       length(substring('qzaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'z(a{80,90}?)'));
SELECT 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc' ~ '^a{80}(?=bc)b+c$',
       substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabb', '^a{80}(?<=aa)(b+)$');
SELECT 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc' ~ '(?<=a{80}b)c',
       substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc', '^(?=a{80}bc$)(a{80})bc$') IS NOT NULL;
SELECT length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab', 'a{70,85}(a+)b+')),
       length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab', 'a{70,85}?(a+)b+')),
       substring('c', 'a{70,85}(b)|c') IS NULL;
SELECT 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbbb' ~ '^a{80}(b+)\1$',
       length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '^(a{80})-\1$'));
SELECT length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '^(a{65,80})-\1$')),
       'baaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabc' ~ '^(b)a{65,80}\1c$';
SELECT substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbb', '^aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa(b+)$'),
       'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbbb' ~ '^aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa(b+)\1$';
SELECT substring('XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXBDzz', '(?i)[a-f]+(z+)');
SELECT length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab', '^(?=a{80}b)(a+)\1b$')),
       length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '^(?=a{80}b)(a+)(b+)\2\1$'));
SELECT length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '^(a{65,80})(b+)\2\1$'));
SELECT length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabbaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabb', '^((a{65,80})(b+))\2\3$')),
       length(substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabccaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab', '^(a{65,80}b)*(c+)\2\1$'));
SELECT substring('abbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', '^(a)(?:\1{0}b){65,80}$'),
       substring('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaabcc', '^a{65,80}(b)(?:\1{0}c)+$'),
       'c' ~ '^(a)(?:\1{0}b){65,80}$|c';
SELECT 'a-b' ~ 'a[---]b', 'a,b' ~ '(?e)a[+--]b',
       substring('ab', 'a([bc])(\1*)'), substring('xy', '((.))(\2){0}');
SELECT substring('foo/bar/baz/quux', '^(.+?)(?:/(.+?))(?:/(.+?)\3)?$'),
       substring('aaaaz', '^(?:(a+)\1)?z$'),
       'z' ~ '^(?:(a+)\1)?z$', substring('z', '^(?:(a+)\1)?z$') IS NULL;
SELECT 'abadef' ~ '^((.)\2|..)\2', substring('aaa', '^((.)\2|..)\2$'),
       substring('abab', '^((.)\2|..)\1$'), 'aaa' ~ '^(..|(.)\2)\2$';
SELECT substring('λ🦉', '^([α-ω🦉]){2}$'), 'é' ~ '^[^α-ω]$', 'λ' ~ '^[α-ω]$';
SELECT substring('aaaaab', '(a|aa)*b'), substring('b', '(a|aa)*b') IS NULL;
SELECT substring('x🦉y', '🦉.'), substring('book', '(.)\1');
SELECT substring('abc' SIMILAR '%#"b#"%' ESCAPE '#');
SELECT substring('abbb' SIMILAR '%#"b%#"%' ESCAPE '#'),
       substring('xλβλ' SIMILAR '%#"λ%#"%' ESCAPE '#'),
       substring('abc' SIMILAR '%#"bc' ESCAPE '#');
SELECT 'abc' SIMILAR TO 'a%c', 'Abc' NOT SIMILAR TO 'a%c',
       'a%c' SIMILAR TO 'a#%c' ESCAPE '#', 'abc' SIMILAR TO 'a%c' ESCAPE NULL;
SELECT substring('abcdef' FROM '2'), substring('abcdef' FROM 2 FOR 3);
SELECT * FROM substring('abcdef' FROM 2);
SELECT * FROM substring('abcdef' SIMILAR '%#"b#"%' ESCAPE '#');
SELECT 'a' ~ ANY (ARRAY['z','a']), 'a' !~ ALL (ARRAY['z','q']),
       'A' ~* ANY ('{z,a}'), 'A' ~* ANY (SELECT 'a'::text);
SELECT 'AAb' ~ 'a+b', 'AAb' ~* 'a+b', 'AAb' ~ 'a+b',
       substring('aaabb', 'a+(b+)'), 'aaabb' ~ 'a+(b+)', substring('aaabb', 'a+(b+)');
SELECT 'aabb' ~ '(a+)\1b+', 'aaab' ~ '(a+)\1b+', 'aabb' ~ '(a+)\1b+';
CREATE TABLE regex_port_test (value text);
INSERT INTO regex_port_test VALUES ('abc'), ('axc'), (NULL);
SELECT value, substring(value, 'a(.)'), substring(value, 2, 1)
FROM regex_port_test WHERE value ~ '^a.c$' ORDER BY value;
SELECT substring(value, 'a(.)') FROM regex_port_test;
SELECT count(substring(value, 'a(.)')) FROM regex_port_test;
SELECT count(substring(value, 'a+(.)c+')) FROM regex_port_test;
SELECT count(substring(value, '(?i)a+(.)c+')) FROM regex_port_test;
SELECT count(substring(value, '(?:b+|(a+)x)c*')) FROM regex_port_test;
SELECT count(substring(value, 'a()')) FROM regex_port_test;
SELECT count(substring(value, '([bx])?a')) FROM regex_port_test;
SELECT count(substring(value, 2)) FROM regex_port_test;
SELECT count(substring(value, substring(value, 1, 1))) FROM regex_port_test;
SELECT count(substring(value, 'a(.)')), count(value) FROM regex_port_test;
SELECT count(*) FROM regex_port_test WHERE value ~ '^a.c$';
SELECT count(*) FROM regex_port_test WHERE value !~* '^A[bx]C$';
SELECT count(*) FROM regex_port_test WHERE value ~ substring(value, 1, 1);
DELETE FROM regex_port_test WHERE value IS NOT NULL;
SELECT count(*) FROM regex_port_test WHERE value ~ '^a.c$';
INSERT INTO regex_port_test VALUES ('aéc'), ('zzzz');
SELECT count(*) FROM regex_port_test WHERE value ~ '^a.c$';
SELECT count(*) FROM regex_port_test WHERE value ~ '^z';
INSERT INTO regex_port_test VALUES ('aaaZ'), ('aaaaz'), ('áaaZ');
SELECT count(*) FROM regex_port_test WHERE value ~* '(a{1,2}?)\1z';
SELECT count(*) FROM regex_port_test WHERE value ~ '(a+)\1a';
SELECT count(substring(value, '(?i)(a+)\1z')) FROM regex_port_test;
DROP TABLE regex_port_test;
CREATE TABLE regex_pattern_rows (value text, pattern text);
INSERT INTO regex_pattern_rows VALUES
  ('abc', 'a.c'), ('ABC', 'a.c'), ('abb', 'a.c'), (NULL, '['), ('abc', NULL),
  ('aéc', 'a.c'), ('aaaZ', '(?i)(a+)\1z'), ('abb', '(.)\1'), ('a', '');
SELECT count(*) FROM regex_pattern_rows WHERE value ~ pattern;
SELECT count(*) FROM regex_pattern_rows WHERE value !~* pattern;
SELECT count(*) FROM regex_pattern_rows WHERE pattern ~ value;
INSERT INTO regex_pattern_rows VALUES ('abc', '[');
SELECT count(*) FROM regex_pattern_rows WHERE value ~ pattern;
DROP TABLE regex_pattern_rows;
SELECT 'D' ~ '()[---D]', 'x' ~ '(?b)^a\{\}x$', 'aax' ~ '(?b)^a\{,2\}x$';
SELECT substring('aaabaab', '(^a)((\1)\3b)+$'),
       'xaaabaab' ~ '(^a)((\1)\3b)+$',
       'xaaabaab' ~ '((?:\A)?a)((\1)\3b)+$';
SELECT 'x
aaabaab' ~ '(?n)(^a)((\1)\3b)+$',
       'x
aaabaab' ~ '(?n)(\Aa)((\1)\3b)+$';
SELECT 'aaab' ~ '(^a)((\1)\3b){2,3}$',
       substring('aaabaab', '(^a)((\1)\3b){2,3}$'),
       'aaabaabaabaab' ~ '(^a)((\1)\3b){2,3}$';
SELECT substring('aabbbbb', '^(a)(?:(?:\1b)*(?:b(b))?b){1,2}\2$'),
       'aabb' ~ '^(a)(?:(?:\1b)*(?:b(b))?b){1,2}\2$',
       'aabb' ~ '^(a)(?:(?:\1b)*(?:b(b))?b){1,2}$';
SELECT substring('aaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabaabc', '^(a)(?:(\1)\2b|ab)+c$');
SELECT substring('aabababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababc', '^(a)(?:\1b?)+c$');
CREATE TABLE regex_staged_retry (value text);
INSERT INTO regex_staged_retry VALUES ('abac'), ('abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababac'),
  ('abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababac');
SELECT count(*) FROM regex_staged_retry WHERE value ~ '^(a)(?:b?\1)+c$';
DROP TABLE regex_staged_retry;
SELECT substring('aabababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababc', '^(a)(?:\1b+)+c$');
SELECT substring('abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababab', '^(ab??)(?:\1(?:b|ab)*){1,5}b*$');
SELECT substring('abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababab
', '(?n)^(ab??)(?:\1(?:b|ab)*){1,5}b*$'),
       'abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababab
' ~ '(?n)^(ab??)(?:\1(?:b|ab)*){1,5}b*\Z';
SELECT substring('abc', '\A([a-c]+?)\Z'),
       substring('abc', '\A\Z([a-c]+)'),
       substring('abc', '([a-c]+)\A\Z');
SELECT 'aλν' ~ '\A[a-cλ-ν]+\Z',
       'aβν' ~ '\A[a-cλ-ν]+\Z',
       'abc' ~ '\A[a-c]{2,3}\Z',
       'abcd' ~ '\A[a-c]{2,3}\Z';
\set VERBOSITY terse
SELECT 'abc' ~ 'a(b';
SELECT 'abc' ~ 'a{2,1}';
SELECT 'abc' ~ 'a{2';
SELECT 'abc' ~ 'a{256';
SELECT 'abc' ~ 'a{256}';
SELECT 'abc' ~ '[[:notaclass:]]';
SELECT 'abc' ~ '[[.notachar.]]';
SELECT 'abc' ~ 'a\z';
SELECT 'abc' ~ '(a)\2';
SELECT 'abc' ~ '^*';
\set VERBOSITY sqlstate
SELECT 'abc' ~ '[z-a]';
SELECT 'abc' ~ '(?f)abc';
SELECT 'a' SIMILAR TO 'a' IN (true);
SELECT true IN (true) SIMILAR TO 'true';
SELECT '1' ~ ANY (SELECT 1);
SELECT 1 ~ ANY (NULL);
SELECT 'aa' ~ '(?=(a))\1';
