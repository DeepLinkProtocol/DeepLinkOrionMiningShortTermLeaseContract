#!/usr/bin/env node
// Rent v16 -> v17 升级 (owner 签名) — 推价钱包可配置(旧写死钱包 0xf050e9C7 私钥 2026-12-19 泄露) + 偏离熔断
// 用法: PREFLIGHT_ONLY=1 NEW_PRICE_SETTER=0x... node scripts/deploy_rent_v17.mjs (只读)
//       NEW_PRICE_SETTER=0x... node scripts/deploy_rent_v17.mjs (真升级)
// 步骤: setCanUpgradeAddress(owner) → 部署 v17 impl → upgradeToAndCall(impl,"0x") → 恢复 canUpgradeAddress 为升级前链上值
//       → setPriceSetter(NEW_PRICE_SETTER) → setMinTokenPrice(20) → setPriceMaxDeviationX(DEVIATION_X, 默认 10, 仅当前价合理时) → 验证 storage 不变
// 全部 type:0 legacy tx (DBC 链对 cast/EIP-1559 不兼容)

import { ethers } from 'ethers'
import fs from 'fs'
import path from 'path'
import { fileURLToPath } from 'url'
import dotenv from 'dotenv'


const __dirname = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(__dirname, '..')
const CENTRAL_ENV = 'C:/Project/Fengxia/deeplink2/project-secret-files-2026-06-12/DeepLinkOrionMiningShortTermLeaseContract/.env'
dotenv.config({ path: fs.existsSync(CENTRAL_ENV) ? CENTRAL_ENV : path.join(repoRoot, '.env') })

const RPC_URL = process.env.RPC_URL || 'https://rpc2.dbcwallet.io'
const CHAIN_ID = 19880818
const RENT_PROXY = process.env.RENT_PROXY || '0xda9efdff9ca7b7065b7706406a1a79c0e483815a'
const OWNER_KEY = process.env.OWNER_KEY
const PREFLIGHT_ONLY = process.env.PREFLIGHT_ONLY === '1'
const NEW_PRICE_SETTER = process.env.NEW_PRICE_SETTER || ''
const DEVIATION_X = BigInt(process.env.DEVIATION_X || '10')
const MIN_TOKEN_PRICE = BigInt(process.env.MIN_TOKEN_PRICE || '20')   // $0.00002 地板
const LEAKED = '0xf050e9c7425a9f6f7496f5dd287f9a3575751fc6'

if (!OWNER_KEY) { console.error('FATAL: OWNER_KEY not set'); process.exit(1) }
if (!ethers.isAddress(NEW_PRICE_SETTER) || NEW_PRICE_SETTER.toLowerCase() === LEAKED || /^0x0{40}$/i.test(NEW_PRICE_SETTER)) { console.error('FATAL: NEW_PRICE_SETTER invalid/leaked'); process.exit(1) }

const artifact = JSON.parse(fs.readFileSync(path.join(repoRoot, 'out/Rent.sol/Rent.json'), 'utf8'))
const bytecode = artifact.bytecode.object || artifact.bytecode
const abi = artifact.abi

const provider = new ethers.JsonRpcProvider(RPC_URL, { chainId: CHAIN_ID, name: 'dbc' }, { staticNetwork: true })
const ownerKey = OWNER_KEY.startsWith('0x') ? OWNER_KEY : '0x' + OWNER_KEY
const wallet = new ethers.Wallet(ownerKey, provider)
const proxy = new ethers.Contract(RENT_PROXY, abi, wallet)

function sectionLog(t) { console.log('\n' + '='.repeat(70) + '\n' + t + '\n' + '='.repeat(70)) }
async function legacy(extra = {}) { const f = await provider.getFeeData(); return { gasPrice: f.gasPrice, type: 0, ...extra } }

async function main() {
  sectionLog('Rent v16 → v17 升级 (可配置 priceSetter + 偏离熔断)' + (PREFLIGHT_ONLY ? '  [PREFLIGHT_ONLY 只读]' : ''))
  console.log('Owner wallet:', wallet.address)
  const balance = await provider.getBalance(wallet.address)
  console.log('Owner DBC balance:', ethers.formatEther(balance))
  if (balance < ethers.parseEther('0.5')) throw new Error('Owner balance too low')
  const curOwner = await proxy.owner()
  const curCanUpgrade = await proxy.canUpgradeAddress()
  const curVersion = await proxy.version()
  const feeToken = await proxy.feeToken()
  const stakingContract = await proxy.stakingContract()
  const lastRentId = await proxy.lastRentId()
  const dlcMarkup = await proxy.dlcPriceMarkupBps()
  const clawbackAdmin = await proxy.clawbackAdmin()
  const maxPriceAge = await proxy.maxPriceAge()
  const priceInfo = await proxy.tokenPriceInfo()
  console.log({ curOwner, curCanUpgrade, curVersion: curVersion.toString(), feeToken, stakingContract, lastRentId: lastRentId.toString(),
    dlcMarkup: dlcMarkup.toString(), clawbackAdmin, maxPriceAge: maxPriceAge.toString(), price: priceInfo[0].toString(), NEW_PRICE_SETTER, DEVIATION_X: DEVIATION_X.toString() })
  if (curOwner.toLowerCase() !== wallet.address.toLowerCase()) throw new Error('Owner mismatch')
  if (curVersion !== 16n && curVersion !== 17n) throw new Error(`Expected version 16/17, got ${curVersion}`)
  // 中途失败重跑时 canUpgradeAddress 可能已被临时设成 owner → 恢复目标必须用升级前的真值(RESTORE_CAN_UPGRADE 显式给)
  const RESTORE_TO = process.env.RESTORE_CAN_UPGRADE || curCanUpgrade
  if (RESTORE_TO.toLowerCase() === wallet.address.toLowerCase()) throw new Error('canUpgradeAddress 现为 owner(上次中途失败?), 请设 RESTORE_CAN_UPGRADE=升级前地址')
  console.log('restore canUpgradeAddress target:', RESTORE_TO)
  const RESUME = curVersion === 17n   // 审查 MEDIUM: 已升级过则只补设置项
  for (const s of (RESUME ? [] : ['0x28', '0x29', '0x2a'])) {
    const v = await provider.getStorage(RENT_PROXY, s)
    if (BigInt(v) !== 0n) throw new Error(`slot ${s} not empty on-chain: ${v}`)
  }
  console.log('Pre-flight 通过 (slot 0x28/0x29/0x2a 为空).')
  if (PREFLIGHT_ONLY) { sectionLog('PREFLIGHT_ONLY — 不发交易'); return }

  let newImplAddr = '(already v17)', tx3 = { hash: '(skipped)' }
  if (!RESUME) {
  sectionLog('Step 1: setCanUpgradeAddress(owner)')
  if (curCanUpgrade.toLowerCase() !== wallet.address.toLowerCase()) {
    const tx1 = await proxy.setCanUpgradeAddress(wallet.address, await legacy({ gasLimit: 1000000n }))
    console.log('  tx1:', tx1.hash); await tx1.wait()
  }
  try {
    sectionLog('Step 2: 部署 v17 impl')
    const factory = new ethers.ContractFactory(abi, bytecode, wallet)
    const newImpl = await factory.deploy(await legacy({ gasLimit: 18000000n }))
    console.log('  deploy tx:', newImpl.deploymentTransaction().hash)
    await newImpl.waitForDeployment()
    newImplAddr = await newImpl.getAddress()
    const code = await provider.getCode(newImplAddr)
    if (!code || code === '0x') throw new Error('new impl codeless (OOG?)')
    if ((await new ethers.Contract(newImplAddr, abi, provider).version()) !== 17n) throw new Error('impl version != 17')
    console.log('  new impl:', newImplAddr, 'version 17 ✓')

    sectionLog('Step 3: upgradeToAndCall')
    tx3 = await proxy.upgradeToAndCall(newImplAddr, '0x', await legacy({ gasLimit: 2500000n }))
    console.log('  tx3:', tx3.hash); await tx3.wait()
    if ((await proxy.version()) !== 17n) throw new Error('post-upgrade version != 17')
  } finally {
    sectionLog('Step 4: 恢复 canUpgradeAddress → ' + RESTORE_TO)
    if ((await proxy.canUpgradeAddress()).toLowerCase() !== RESTORE_TO.toLowerCase()) {
      const tx4 = await proxy.setCanUpgradeAddress(RESTORE_TO, await legacy({ gasLimit: 1000000n }))
      console.log('  tx4:', tx4.hash); await tx4.wait()
    }
    if ((await proxy.canUpgradeAddress()).toLowerCase() !== RESTORE_TO.toLowerCase()) throw new Error('restore canUpgradeAddress failed')
    console.log('  ✓')
  }
  }

  if ((await proxy.canUpgradeAddress()).toLowerCase() !== RESTORE_TO.toLowerCase()) {
    const txr = await proxy.setCanUpgradeAddress(RESTORE_TO, await legacy({ gasLimit: 1000000n })); console.log('  restore tx:', txr.hash); await txr.wait()
  }
  sectionLog('Step 5: setPriceSetter + setMinTokenPrice + setPriceMaxDeviationX')
  if ((await proxy.priceSetter()).toLowerCase() !== NEW_PRICE_SETTER.toLowerCase()) {
    const tx5 = await proxy.setPriceSetter(NEW_PRICE_SETTER, await legacy({ gasLimit: 1000000n }))
    console.log('  tx5:', tx5.hash); await tx5.wait()
  } else console.log('  priceSetter 已是新钱包, skip')
  if ((await proxy.minTokenPrice()) !== MIN_TOKEN_PRICE) {
    const txf = await proxy.setMinTokenPrice(MIN_TOKEN_PRICE, await legacy({ gasLimit: 1000000n }))
    console.log('  txFloor:', txf.hash); await txf.wait()
  } else console.log('  minTokenPrice 已设, skip')
  // 审查 MEDIUM: 若泄露钥匙在升级前推了离谱价, 先开熔断会让新钱包一次改不回来 → 只在当前价合理时开
  const curP = (await proxy.tokenPriceInfo())[0]
  let deviationSet = false
  if ((await proxy.priceMaxDeviationX()) === DEVIATION_X) { deviationSet = true; console.log('  熔断已设, skip') }
  else if (curP >= MIN_TOKEN_PRICE / DEVIATION_X && curP <= MIN_TOKEN_PRICE * DEVIATION_X) {
    const tx6 = await proxy.setPriceMaxDeviationX(DEVIATION_X, await legacy({ gasLimit: 1000000n }))
    console.log('  tx6:', tx6.hash); await tx6.wait(); deviationSet = true
  } else console.log('  ⚠️ 当前链上价', curP.toString(), '不在合理区间, 暂不开熔断: 先让新钱包推正确价, 再 setPriceMaxDeviationX')

  sectionLog('Step 6: 验证')
  const chk = {
    version: (await proxy.version()).toString(), owner: await proxy.owner(), feeToken: await proxy.feeToken(), stakingContract: await proxy.stakingContract(),
    lastRentId: (await proxy.lastRentId()).toString(), dlcMarkup: (await proxy.dlcPriceMarkupBps()).toString(), clawbackAdmin: await proxy.clawbackAdmin(),
    maxPriceAge: (await proxy.maxPriceAge()).toString(), price: (await proxy.tokenPriceInfo())[0].toString(),
    priceSetter: await proxy.priceSetter(), minTokenPrice: (await proxy.minTokenPrice()).toString(), priceMaxDeviationX: (await proxy.priceMaxDeviationX()).toString(), canUpgradeAddress: await proxy.canUpgradeAddress(),
  }
  console.log(chk)
  const lr2 = BigInt(chk.lastRentId)
  if (chk.version !== '17') throw new Error('version')
  if (chk.owner.toLowerCase() !== curOwner.toLowerCase()) throw new Error('owner changed')
  if (chk.feeToken.toLowerCase() !== feeToken.toLowerCase()) throw new Error('feeToken moved')
  if (chk.stakingContract.toLowerCase() !== stakingContract.toLowerCase()) throw new Error('stakingContract moved')
  if (!(lr2 >= lastRentId && lr2 < lastRentId + 1000n)) throw new Error('lastRentId insane')
  if (chk.dlcMarkup !== dlcMarkup.toString()) throw new Error('dlcMarkup moved')
  if (chk.clawbackAdmin.toLowerCase() !== clawbackAdmin.toLowerCase()) throw new Error('clawbackAdmin moved')
  if (chk.maxPriceAge !== maxPriceAge.toString()) throw new Error('maxPriceAge moved')
  if (chk.price !== priceInfo[0].toString()) throw new Error('price moved')
  if (chk.priceSetter.toLowerCase() !== NEW_PRICE_SETTER.toLowerCase()) throw new Error('priceSetter not set')
  if (chk.minTokenPrice !== MIN_TOKEN_PRICE.toString()) throw new Error('floor not set')
  if (deviationSet && chk.priceMaxDeviationX !== DEVIATION_X.toString()) throw new Error('deviation not set')
  sectionLog('✅ Rent v17 完成  impl=' + newImplAddr + '  upgrade tx=' + tx3.hash)
}

main().catch(err => { console.error('\n❌ 失败:', err.message || err); process.exit(1) })
