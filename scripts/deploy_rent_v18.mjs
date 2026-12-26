#!/usr/bin/env node
// Rent v17 -> v18: removeAdminsFromRentWhiteList, then removes the retired wallets (feng 13966, 2026-12-26).
//   node scripts/deploy_rent_v18.mjs                      check only, sends nothing
//   RPC_URL=http://127.0.0.1:PORT EXEC=rehearsal node ... on an anvil copy of the chain
//   EXEC=rent-v18 node scripts/deploy_rent_v18.mjs        for real
// Every run looks at the chain and does only what is left: after an error run it again.
import { ethers } from 'ethers'
import fs from 'fs'
import path from 'path'
import { fileURLToPath } from 'url'
import dotenv from 'dotenv'

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
dotenv.config({ path: 'C:/Project/Fengxia/deeplink2/project-secret-files-2026-06-12/DeepLinkOrionMiningShortTermLeaseContract/.env' })
const RPC = process.env.RPC_URL || 'https://rpc3.dbcwallet.io'
const LOCAL = /127\.0\.0\.1|localhost/.test(RPC)
const RENT = '0xda9efdff9ca7b7065b7706406a1a79c0e483815a'
const OWNER = '0x244f8191010a9C20aaE96DC4afa4E1D63983802E'
const CAN_UPGRADE = '0xa7b0FA657331DE35D31b6c91e7EadcB3399c12eB' // stays this address before and after
const IMPL_FILE = path.join(root, LOCAL ? '.rent_v18_impl.local' : '.rent_v18_impl')
const RETIRED = [
  '0x36Ede4Fe3CD9F270747f07c15D8098F10dF6D8e8', '0x584B0E811e5597f4343Bb2A2972F9A3234B6FEF6',
  '0x0aF6C81bd80dFeDe3BB4482901F38b467D872bAf', '0xC77A881aBEF449F5633dBfe79247Ef9334360CE3', '0x78Ab7E5a8012daAFc6845feBF4D06b9CE1da56A6',
  '0x33a5A80a09bAA9F728eBF5CA5E4D0A6a15133BD5', '0x29c542C44F1a4C589969Eb251ac8EDCf24534B6b', '0x38f46c68543bbF4E148514861747532cbDC2F680',
  '0xCF5bF540789C733ed878013d4C9BDf0015CEE7a6', '0x64E10818aBe4AE4B9E8aEfCaDcCe3e8C31613C72', '0xA235d649d7ed68B917E8ceE2D1b9CdC7BB8a438E',
  '0x1b84C41f2e4B8B5b79D1FC9596Fc754C208949AE', '0x8877B8362CC20708DBcA6557Fd778fE75B370700', '0x6DcEE0E87CB8B84e0fB1bFB1dd29a73A783a174b',
]
const IN_USE = [ // must keep the right: whitelist wallet, monthly rental payers
  '0x244f8191010a9C20aaE96DC4afa4E1D63983802E', '0x277bf037bFC58D5E160a44CA427b378512D3679D', '0x6BC807905E4259C1FC4DC0606a2130a336C58B05',
  '0x8943ebA44D2ed24ea7cEB1BB7F198859E187f9CE', '0x857d0f3fe9E5AF9fff167a0C6994C02939DEc0fA', '0x0D7453ec99301f7aC9B1d6a725F39a554fb9ea47',
  '0xE7F04aac1B6590D96eEEf7250eF550ddb45a6A4a', '0x5CA6eacaC8124834628Fed9aA73EE28151f6e7fa', '0x43a10362553c82313d0c6334c6db5b6151eCB660',
  '0xc557918f9b1A5CA2fdB3e1768e20bd309Cc4e4B1', '0x6C25caEfE51Ff4f56eb7BA5f350Cc59Ca2D68Cc2', '0x564B0De442464624f15B616134025aD4b61fCABf',
  '0xD369C5f3404C49B300186734D22093dF9435a8D2',
]
const stop = (m) => { console.error('STOP:', m); process.exit(1) }
if (RETIRED.some((a) => IN_USE.includes(a))) stop('an address is in both lists')

const art = JSON.parse(fs.readFileSync(path.join(root, 'out/Rent.sol/Rent.json'), 'utf8'))
const p = new ethers.JsonRpcProvider(RPC, { chainId: 19880818, name: 'dbc' }, { staticNetwork: true, cacheTimeout: -1 })
const key = process.env.OWNER_KEY || stop('OWNER_KEY missing')
const w = new ethers.Wallet(key.startsWith('0x') ? key : '0x' + key, p)
if (w.address !== OWNER) stop('key is not the owner')
const rent = new ethers.Contract(RENT, art.abi, w)
const KEEP = ['owner', 'canUpgradeAddress', 'feeToken', 'stakingContract', 'dlcPriceMarkupBps', 'clawbackAdmin', 'maxPriceAge', 'priceSetter', 'priceMaxDeviationX', 'minTokenPrice', 'voteThreshold', 'oracle']
const snap = async () => Object.fromEntries(await Promise.all(KEEP.map(async (k) => [k, String(await rent[k]())])))
const has = async (list) => (await Promise.all(list.map(async (a) => [a, await rent.adminsToSetRentWhiteList(a)]))).filter(([, v]) => v).map(([a]) => a)
const IMPL_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc'
const implNow = async () => ethers.getAddress('0x' + (await p.getStorage(RENT, IMPL_SLOT)).slice(26))
const send = async (name, make, gasLimit) => {
  const tx = await make({ type: 0, gasPrice: (await p.getFeeData()).gasPrice, gasLimit })
  console.log(' ', name, tx.hash)
  const r = await tx.wait(1, 180000)
  if (r.status !== 1) throw new Error(name + ' failed')
  return tx
}

const before = await snap()
const version = await rent.version()
const [count, lastId] = [await rent.rentWhitelistCount(), await rent.lastRentId()]
console.log(before, { version: String(version), impl: await implNow(), rentWhitelistCount: String(count), lastRentId: String(lastId), DBC: ethers.formatEther(await p.getBalance(OWNER)) })
if (before.owner !== OWNER) stop('owner is different')
if (version !== 17n && version !== 18n) stop('unexpected version')
if (before.canUpgradeAddress !== CAN_UPGRADE && before.canUpgradeAddress !== OWNER) stop('unexpected upgrade address')
const [oldLeft, inUse] = [await has(RETIRED), await has(IN_USE)]
console.log('retired wallets with the right:', oldLeft.length, '| wallets in use with the right:', inUse.length, 'of', IN_USE.length)
if (inUse.length !== IN_USE.length) stop('a wallet in use has no right already now')
if (!process.env.EXEC) { console.log('CHECK ONLY, nothing sent'); process.exit(0) }
if (process.env.EXEC !== (LOCAL ? 'rehearsal' : 'rent-v18')) stop('EXEC is wrong')
if (LOCAL && !String(await p.send('web3_clientVersion', [])).startsWith('anvil')) stop('not anvil')

try {
  if (version === 17n) {
    // 1. the new code, checked byte by byte (immutable: the contract knows its own address)
    let impl = fs.existsSync(IMPL_FILE) ? fs.readFileSync(IMPL_FILE, 'utf8').trim() : ''
    if (!impl || (await p.getCode(impl)) === '0x') {
      let c
      await send('deploy', async (o) => { c = await new ethers.ContractFactory(art.abi, art.bytecode.object, w).deploy(o); return c.deploymentTransaction() }, 18000000n)
      impl = await c.getAddress(); fs.writeFileSync(IMPL_FILE, impl)
    }
    const mask = (hex) => { let h = hex.slice(2); for (const refs of Object.values(art.deployedBytecode.immutableReferences || {})) for (const { start, length } of refs) h = h.slice(0, start * 2) + '0'.repeat(length * 2) + h.slice((start + length) * 2); return h.toLowerCase() }
    if (mask(await p.getCode(impl)) !== mask(art.deployedBytecode.object)) throw new Error('code on chain is not our build')
    console.log('  new code', impl, 'is our build')
    // 2. switch
    if (before.canUpgradeAddress !== OWNER) await send('upgrade right to the owner', (o) => rent.setCanUpgradeAddress(OWNER, o), 1000000n)
    await rent.upgradeToAndCall.staticCall(impl, '0x')
    await send('upgrade', (o) => rent.upgradeToAndCall(impl, '0x', o), 2500000n)
  }
} finally {
  if ((await rent.canUpgradeAddress()) !== CAN_UPGRADE) await send('upgrade right back', (o) => rent.setCanUpgradeAddress(CAN_UPGRADE, o), 1000000n)
}
if ((await rent.version()) !== 18n) throw new Error('version is not 18')
// 3. remove
const left = await has(RETIRED)
if (left.length) {
  const est = await rent.removeAdminsFromRentWhiteList.estimateGas(left)
  await send('remove ' + left.length + ' retired wallets', (o) => rent.removeAdminsFromRentWhiteList(left, o), est * 2n > 1000000n ? est * 2n : 1000000n)
}
// 4. check
const after = await snap()
const wrong = KEEP.filter((k) => after[k] !== (k === 'canUpgradeAddress' ? CAN_UPGRADE : before[k]))
const [oldAfter, useAfter, countAfter, idAfter] = [await has(RETIRED), await has(IN_USE), await rent.rentWhitelistCount(), await rent.lastRentId()]
console.log({ version: String(await rent.version()), impl: await implNow(), changed: wrong, retiredLeft: oldAfter.length, inUse: useAfter.length, rentWhitelistCount: String(countAfter), lastRentId: String(idAfter) })
const ok = !wrong.length && !oldAfter.length && useAfter.length === IN_USE.length && countAfter + 50n > count && idAfter >= lastId
console.log(ok ? 'DONE' : 'NOT RIGHT, look above'); process.exit(ok ? 0 : 1)
