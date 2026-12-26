#!/usr/bin/env node
// Rent v17 -> v18 and NFTStaking v18 -> v19 (owner can remove whitelist admins / DLC client wallets), then removes
// every retired wallet and replaces the 5 fault-report admins (feng 13966, 2026-12-26). Old private keys are stolen.
//   node scripts/remove_old_admins_2026-12-26.mjs                       check only, sends nothing
//   RPC_URL=http://127.0.0.1:PORT EXEC=rehearsal node scripts/...       on an anvil copy of the chain
//   EXEC=remove-old-admins node scripts/...                            for real
// Every run looks at the chain and does only what is left: after any error run it again.
import { ethers } from 'ethers'
import fs from 'fs'
import path from 'path'
import { fileURLToPath } from 'url'
import dotenv from 'dotenv'

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
dotenv.config({ quiet: true, path: 'C:/Project/Fengxia/deeplink2/project-secret-files-2026-06-12/DeepLinkOrionMiningShortTermLeaseContract/.env' })
const RPC = process.env.RPC_URL || 'https://rpc3.dbcwallet.io'
const LOCAL = /127\.0\.0\.1|localhost/.test(RPC)
const OWNER = '0x244f8191010a9C20aaE96DC4afa4E1D63983802E'
const CAN_UPGRADE = '0xa7b0FA657331DE35D31b6c91e7EadcB3399c12eB' // the same before and after
const stop = (m) => { console.error('STOP:', m); process.exit(1) }

const TARGETS = [
  {
    name: 'Rent', address: '0xda9efdff9ca7b7065b7706406a1a79c0e483815a', from: 17n, to: 18n, codeHash: '0xe5663d56ff37dff25e2543f2f5bebb6f5516689e68e476290fa2e49ca3a93656',
    setUpgrade: 'setCanUpgradeAddress', has: 'adminsToSetRentWhiteList', remove: 'removeAdminsFromRentWhiteList',
    same: ['owner', 'feeToken', 'stakingContract', 'dlcPriceMarkupBps', 'clawbackAdmin', 'maxPriceAge', 'priceSetter', 'priceMaxDeviationX', 'minTokenPrice', 'voteThreshold', 'oracle'],
    grows: ['lastRentId'],
    keep: ['0x244f8191010a9C20aaE96DC4afa4E1D63983802E', '0x277bf037bFC58D5E160a44CA427b378512D3679D', '0x6BC807905E4259C1FC4DC0606a2130a336C58B05', // owner, whitelist wallet, payers
      '0x8943ebA44D2ed24ea7cEB1BB7F198859E187f9CE', '0x857d0f3fe9E5AF9fff167a0C6994C02939DEc0fA', '0x0D7453ec99301f7aC9B1d6a725F39a554fb9ea47', '0xE7F04aac1B6590D96eEEf7250eF550ddb45a6A4a', '0x5CA6eacaC8124834628Fed9aA73EE28151f6e7fa',
      '0x43a10362553c82313d0c6334c6db5b6151eCB660', '0xc557918f9b1A5CA2fdB3e1768e20bd309Cc4e4B1', '0x6C25caEfE51Ff4f56eb7BA5f350Cc59Ca2D68Cc2', '0x564B0De442464624f15B616134025aD4b61fCABf', '0xD369C5f3404C49B300186734D22093dF9435a8D2'],
    drop: [
      '0xC77A881aBEF449F5633dBfe79247Ef9334360CE3', '0x78Ab7E5a8012daAFc6845feBF4D06b9CE1da56A6', '0x33a5A80a09bAA9F728eBF5CA5E4D0A6a15133BD5', '0x29c542C44F1a4C589969Eb251ac8EDCf24534B6b',
      '0x38f46c68543bbF4E148514861747532cbDC2F680', '0xCF5bF540789C733ed878013d4C9BDf0015CEE7a6', '0x64E10818aBe4AE4B9E8aEfCaDcCe3e8C31613C72', '0xA235d649d7ed68B917E8ceE2D1b9CdC7BB8a438E',
      '0x1b84C41f2e4B8B5b79D1FC9596Fc754C208949AE', '0x8877B8362CC20708DBcA6557Fd778fE75B370700', '0x6DcEE0E87CB8B84e0fB1bFB1dd29a73A783a174b', '0xceA7dC4162d44c8d6b47E6eDF395431068F62bd9',
      '0x36Ede4Fe3CD9F270747f07c15D8098F10dF6D8e8', '0x14aeb385EFc82d4D59A2a892F71BDA9e751b7659', '0x0aF6C81bd80dFeDe3BB4482901F38b467D872bAf', '0xd8f37FD37dC91b24fdcf6a19F4A1eC80De517e0B',
      '0xCc76962C3D2f1673390F67191801f09B80c887E2', '0x82973867d3562efEE783854A74263DF866660C13', '0xDA9EfdfF9CA7B7065b7706406a1a79C0e483815A', '0xEc953e1E621BDDFe73df590bF4eace6523CDB911',
      '0x584B0E811e5597f4343Bb2A2972F9A3234B6FEF6',
    ],
  },
  {
    name: 'NFTStaking', address: '0x6268aba94d0d0e4fb917cc02765f631f309a7388', from: 18n, to: 19n, codeHash: '0xd993549d98ed447184e5c6ab3aedabb3d3a00b87663d99135b41b69625b75e22',
    setUpgrade: 'setUpgradeAddress', has: 'dlcClientWalletAddress', remove: 'removeDLCClientWallets',
    same: ['owner', 'stakeAdmin', 'payoutAdmin', 'platformFeeRate', 'maxExtraRentFeeInUSDPerMinutes', 'rentContract', 'dbcAIContract', 'nftToken', 'rewardToken', 'rewardStartAtTimestamp'],
    grows: [],
    keep: ['0x41f4512873c76235Db809370D367c8E28cB161d7', '0xF351e1c1caa760224EbcF27f01d95CA5CA915653', '0x86fAF4267D599D6aAC3F4AC60D48E3Eb72d55630', '0x420dC7268C0664748727dAB92230486E174F93d6', '0x59e3Dee3390Eed5d15E554ec069164B5D3071527', // control_rent 0-8
      '0x46DC43b4cb23978586d2408D46bEFc79C5B295cF', '0x65b0004B519d5a91c96AC1f6c6F756Af23427146', '0x10e1FeaF53eb2b50585Cf88E7F4351D565D90bcb', '0x36315F2433Eaf6037c3819f8cCCEC6699Aa78080'],
    drop: [
      '0xcBCC2db97aABde025e07ba30b3b2236AA54c7D54', '0xB0a1DE711b759FE1532E2131d18dE5f9C888A3d7', '0x4a72Fe785EaF87dCb1b73c663ebeA7F90f55FDBa', '0x30A9045DD4157edF325427eE7d23827A0C794C32',
      '0xC32F8979a03E9edC5f9f6b6977F6bB81f487f1B9', '0xd71875823A7Ae251Cc01f9eEd84981Ac6f5b2bB7', '0x68f3d7B52DE2109106FA80b4bF827A73736cb5CA', '0x8F4f158a696f2a9dB0DBB53c995ED0E979229Eef',
      '0xEa2fE0B86d6a0aFf6ba831FBfF4d7Dbfa8934BFf', '0x0aF6C81bd80dFeDe3BB4482901F38b467D872bAf', '0x22D6BCd96d8Df1190bDBb8cb424f5F18767bC97A',
    ],
  },
]
// The 5 who can vote a machine out: two were stolen, three have unknown holders. Now five of our own, none on a server.
const FAULT_ADMINS = [OWNER, CAN_UPGRADE, '0xf840316b4e23DC97ae16C858C14BB692E75F5105', '0x595404e80D599D71bA807C6D02A58cd1538951Dd', '0x121b3626b4abd9168127644e0B7Be299AB3Fdbb2']

const p = new ethers.JsonRpcProvider(RPC, { chainId: 19880818, name: 'dbc' }, { staticNetwork: true, cacheTimeout: -1 })
const key = process.env.OWNER_KEY || stop('OWNER_KEY missing')
const w = new ethers.Wallet(key.startsWith('0x') ? key : '0x' + key, p)
if (w.address !== OWNER) stop('key is not the owner')
const IMPL_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc'
const send = async (name, make, gasLimit) => {
  const tx = await make({ type: 0, gasPrice: (await p.getFeeData()).gasPrice, gasLimit })
  console.log(' ', name, tx.hash)
  const r = await tx.wait(1, 180000)
  if (r.status !== 1) throw new Error(name + ' failed')
  return tx
}
for (const t of TARGETS) {
  t.art = JSON.parse(fs.readFileSync(path.join(root, `out/${t.name}.sol/${t.name}.json`), 'utf8'))
  if (ethers.keccak256(t.art.bytecode.object) !== t.codeHash) stop(`out/ holds another build of ${t.name}: run forge build on this branch`)
  if (t.keep.some((a) => t.drop.includes(a))) stop('an address is in both lists')
  t.c = new ethers.Contract(t.address, t.art.abi, w)
  t.implFile = path.join(root, `.impl_${t.name}_v${t.to}${LOCAL ? '.local' : ''}`)
}
const get = async (t, keys) => Object.fromEntries(await Promise.all(keys.map(async (k) => [k, String(await t.c[k]())])))
const holders = async (t, list) => (await Promise.all(list.map(async (a) => [a, await t.c[t.has](a)]))).filter(([, v]) => v).map(([a]) => a)
const beneficiary = async (t) => t.name === 'NFTStaking' ? String(await t.c.globalBeneficiaryInfos(0)) : ''
const faultAdmins = async () => Promise.all([0, 1, 2, 3, 4].map((i) => TARGETS[0].c.adminsToApprove(i)))
const look = async (t) => ({ version: await t.c.version(), up: await t.c.canUpgradeAddress(), same: await get(t, t.same), grows: await get(t, t.grows), keep: (await holders(t, t.keep)).length, drop: (await holders(t, t.drop)).length, fee: await beneficiary(t) })

for (const t of TARGETS) {
  const s = t.before = await look(t)
  console.log(t.name, { version: String(s.version), upgradeAddress: s.up, ...s.same, ...s.grows, fee: s.fee, keepHaveRight: `${s.keep}/${t.keep.length}`, toRemove: `${s.drop}/${t.drop.length}` })
  if (s.same.owner !== OWNER) stop('owner is different')
  if (s.version !== t.from && s.version !== t.to) stop('unexpected version')
  if (s.up !== CAN_UPGRADE && s.up !== OWNER) stop('unexpected upgrade address')
  if (s.keep !== t.keep.length) stop('a wallet in use has no right already now')
}
console.log('fault admins', (await faultAdmins()).join(' '), '| DBC', ethers.formatEther(await p.getBalance(OWNER)))
if (!process.env.EXEC) { console.log('CHECK ONLY, nothing sent'); process.exit(0) }
if (process.env.EXEC !== (LOCAL ? 'rehearsal' : 'remove-old-admins')) stop('EXEC is wrong')
if (LOCAL && !String(await p.send('web3_clientVersion', [])).startsWith('anvil')) stop('not anvil')

const mask = (t, hex) => { let h = hex.slice(2); for (const refs of Object.values(t.art.deployedBytecode.immutableReferences || {})) for (const { start, length } of refs) h = h.slice(0, start * 2) + '0'.repeat(length * 2) + h.slice((start + length) * 2); return h.toLowerCase() }
const upgrade = async (t) => {
  let impl = fs.existsSync(t.implFile) ? fs.readFileSync(t.implFile, 'utf8').trim() : ''
  if (!impl || (await p.getCode(impl)) === '0x') {
    let c
    await send('deploy ' + t.name, async (o) => { c = await new ethers.ContractFactory(t.art.abi, t.art.bytecode.object, w).deploy(o); return c.deploymentTransaction() }, 18000000n)
    impl = await c.getAddress(); fs.writeFileSync(t.implFile, impl)
  }
  if (mask(t, await p.getCode(impl)) !== mask(t, t.art.deployedBytecode.object)) throw new Error(`code at ${impl} is not our build: delete ${t.implFile} and run again`)
  console.log('  new code', impl, 'is our build')
  try {
    if ((await t.c.canUpgradeAddress()) !== OWNER) await send('upgrade right to the owner', (o) => t.c[t.setUpgrade](OWNER, o), 1000000n)
    await t.c.upgradeToAndCall.staticCall(impl, '0x')
    await send('upgrade ' + t.name, (o) => t.c.upgradeToAndCall(impl, '0x', o), 2500000n)
  } finally {
    if ((await t.c.canUpgradeAddress()) !== CAN_UPGRADE) await send('upgrade right back', (o) => t.c[t.setUpgrade](CAN_UPGRADE, o), 1000000n)
  }
}
let ok = true
try {
  for (const t of TARGETS) {
    console.log('---', t.name)
    if (t.before.version === t.from) await upgrade(t)
    if ((await t.c.version()) !== t.to) throw new Error('version is not ' + t.to)
    const left = await holders(t, t.drop)
    if (left.length) {
      const est = await t.c[t.remove].estimateGas(left)
      await send(`remove ${left.length} wallets`, (o) => t.c[t.remove](left, o), est * 2n > 1000000n ? est * 2n : 1000000n)
    }
  }
  if ((await faultAdmins()).join() !== FAULT_ADMINS.join()) await send('new fault admins', (o) => TARGETS[0].c.setAdminsToApproveMachineFaultReporting(FAULT_ADMINS, o), 1000000n)
} catch (e) { ok = false; console.log('ERROR:', e.shortMessage || e.message) }

for (const t of TARGETS) {
  if ((await t.c.canUpgradeAddress()) !== CAN_UPGRADE) await send('upgrade right back', (o) => t.c[t.setUpgrade](CAN_UPGRADE, o), 1000000n)
  const s = await look(t), b = t.before
  const changed = t.same.filter((k) => s.same[k] !== b.same[k]).concat(s.fee !== b.fee ? ['fee'] : [], t.grows.filter((k) => BigInt(s.grows[k]) < BigInt(b.grows[k])))
  const impl = ethers.getAddress('0x' + (await p.getStorage(t.address, IMPL_SLOT)).slice(26))
  const good = s.version === t.to && s.up === CAN_UPGRADE && !changed.length && s.drop === 0 && s.keep === t.keep.length
  console.log(t.name, { version: String(s.version), impl, upgradeAddress: s.up, changed, removedLeft: s.drop, keep: `${s.keep}/${t.keep.length}`, good })
  ok = ok && good
}
ok = ok && (await faultAdmins()).join() === FAULT_ADMINS.join()
console.log(ok ? 'DONE' : 'NOT FINISHED: run it again'); process.exit(ok ? 0 : 1)
