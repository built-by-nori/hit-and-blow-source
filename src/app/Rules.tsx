import { Link } from 'react-router'
import { Digits } from './GameUI'
import { useSession } from './session'
import { PageHeading } from './ui'

const examples = [
  ['427', '123', 1, 0], ['427', '742', 0, 3], ['427', '479', 1, 1],
  ['427', '890', 0, 0], ['427', '427', 3, 0], ['012', '021', 1, 2],
]

export function RulesBody() {
  const { t } = useSession()
  return <div className="stack rules-steps">
    <section className="card stack">
      <h2>STEP 1 · {t('秘密の数字を決める', 'Set a secret number')}</h2>
      <Digits value="427" label={t('秘密の数字の例', 'Example secret number')} />
      <p>{t('60秒以内に異なる数字を3つ選びます。先頭は0でも構いません。', 'Choose three different digits within 60 seconds. Zero can come first.')}</p>
    </section>
    <section className="card stack">
      <h2>STEP 2 · {t('交互に推理する', 'Take turns guessing')}</h2>
      <p className="muted">{t('相手の秘密の数字の例', 'Example opponent’s secret')} 427</p>
      <Digits value="479" label={t('推理の例', 'Example guess')} highlights={['hit', 'blow']} />
      <div className="grid rule-judgements">
        <div className="hit"><strong>1 HIT</strong><span>{t('数字と位置が一致', 'Digit and position match')}</span></div>
        <div className="blow"><strong>1 BLOW</strong><span>{t('数字のみ一致', 'Digit matches')}</span></div>
      </div>
      <p className="muted">{t('1手番は90秒です。実戦では一致した数字の位置は表示しません。', 'Each turn lasts 90 seconds. In a match, the game only shows the HIT and BLOW counts.')}</p>
      <details><summary>{t('ほかの判定例を見る', 'See more scoring examples')}</summary>
        <table className="score-table"><thead><tr>
          <th scope="col">{t('秘密の数字', 'Secret')}</th><th scope="col">{t('推理', 'Guess')}</th><th scope="col">HIT</th><th scope="col">BLOW</th>
        </tr></thead><tbody>{examples.map(([secret, guess, hit, blow]) => <tr key={guess}>
          <td>{secret}</td><td>{guess}</td><td><span className="hit">{hit}</span></td><td><span className="blow">{blow}</span></td>
        </tr>)}</tbody></table>
      </details>
    </section>
    <section className="card stack">
      <h2>STEP 3 · {t('3 HITで正解', 'Solve with 3 HITs')}</h2>
      <h3>{t('勝敗と最終手番', 'Winning and the final turn')}</h3>
      <p>{t('少ない推理回数で正解した側の勝ちです。先攻が正解すると、後攻に同じ回数の最終手番があり、その手で正解すれば引き分けです。', 'The player who solves the number in fewer guesses wins. If the first player solves it, the second player gets a final turn at the same guess count and draws if they solve it.')}</p>
    </section>
    <section className="card muted">
      <p>{t('棄権と手番の時間切れは敗北です。通信が切断されても時計は進みます。設定が時間内に完了しない場合、試合は不成立です。', 'Forfeiting or running out of turn time is a loss. The clock continues during a disconnect. A match does not start if setup runs out of time.')}</p>
      <p>{t('開始済みのランダム対戦は公開一覧から観戦できます。ルーム対戦は観戦用の招待URLまたはコードから入れます。観戦者は推理履歴を閲覧できます。', 'Live random matches can be watched from the public list. Room matches can be watched using a spectator invitation or room code. Spectators can see the guess history.')}</p>
    </section>
  </div>
}

export function Rules() {
  const { t } = useSession()
  return <>
    <PageHeading>{t('遊び方', 'How to play')}</PageHeading>
    <section className="info center">
      <h2>{t('相手の数字を当てよう！', 'Guess your opponent’s number!')}</h2>
      <p className="muted">{t('少ない推理回数で正解を目指します。', 'Try to solve it in as few guesses as possible.')}</p>
    </section>
    <RulesBody />
    <Link className="button primary" to="/random">{t('対戦する', 'Play')}</Link>
  </>
}
