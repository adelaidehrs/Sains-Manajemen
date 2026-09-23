#property strict
#property version   "1.00"
#property description "Industrial-grade backtest-only EA: trend + breakout + volatility filter + ATR risk management"
#property description "No martingale, no grid, no HFT. One position per symbol."

#include <Trade/Trade.mqh>

CTrade trade;

// --------------------------- Inputs ---------------------------------
input ulong           InpMagic                    = 26092201;
input ENUM_TIMEFRAMES InpSignalTF                 = PERIOD_H1;
input double          InpRiskPct                  = 0.40;   // risk per trade, % equity
input double          InpMaxMarginUsePct          = 15.0;   // cap estimated margin use, % equity
input double          InpHardMaxEquityDDPct       = 28.0;   // hard equity DD lock
input double          InpMonthlyProfitLockPct     = 4.0;    // stop new entries after monthly target
input double          InpMonthlyLossLockPct       = 5.0;    // stop new entries after monthly loss limit
input int             InpFastEMA                  = 50;
input int             InpSlowEMA                  = 200;
input int             InpADXPeriod                = 14;
input double          InpMinADX                   = 20.0;
input int             InpATRPeriod                = 14;
input double          InpSL_ATR                   = 2.0;
input double          InpRewardRisk               = 2.0;
input int             InpBreakoutLookback         = 20;
input double          InpMaxSpreadATRFrac         = 0.08;   // max spread as fraction of ATR
input double          InpTrailStartATR            = 1.50;
input double          InpTrailATR                 = 1.25;
input int             InpMinBarsBetweenEntries    = 3;
input int             InpDeviationPoints          = 20;
input int             InpMinTradesForTesterScore  = 80;

// --------------------------- State ----------------------------------
int      hFast = INVALID_HANDLE;
int      hSlow = INVALID_HANDLE;
int      hADX  = INVALID_HANDLE;
int      hATR  = INVALID_HANDLE;
datetime g_lastBarTime = 0;
datetime g_lastEntryBarTime = 0;
double   g_peakEquity = 0.0;
double   g_monthStartEquity = 0.0;
int      g_monthKey = -1;
bool     g_monthLocked = false;
bool     g_hardLocked = false;

// --------------------------- Helpers --------------------------------
int MonthKey(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return dt.year * 100 + dt.mon;
}

double ClampVolume(double lots)
{
   double vmin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vstep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(vstep <= 0.0) return 0.0;

   lots = MathMin(vmax, MathMax(vmin, lots));
   lots = MathFloor(lots / vstep + 1e-9) * vstep;

   int digits = 2;
   if(vstep >= 1.0) digits = 0;
   else if(vstep >= 0.1) digits = 1;
   else if(vstep >= 0.01) digits = 2;
   else if(vstep >= 0.001) digits = 3;
   else digits = 4;

   return NormalizeDouble(lots, digits);
}

bool HasOwnPosition()
{
   if(!PositionSelect(_Symbol))
      return false;
   long magic = (long)PositionGetInteger(POSITION_MAGIC);
   return ((ulong)magic == InpMagic);
}

void CloseOwnPosition(const string reason)
{
   if(!HasOwnPosition()) return;
   if(!trade.PositionClose(_Symbol, (ulong)InpDeviationPoints))
      Print("Close failed [", reason, "] retcode=", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
}

void ResetMonthIfNeeded()
{
   int key = MonthKey(TimeCurrent());
   if(key != g_monthKey)
   {
      g_monthKey = key;
      g_monthStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      g_monthLocked = false;
   }
}

void UpdateRiskLocks()
{
   ResetMonthIfNeeded();

   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq <= 0.0) return;

   if(eq > g_peakEquity)
      g_peakEquity = eq;

   if(g_peakEquity > 0.0)
   {
      double dd = 100.0 * (g_peakEquity - eq) / g_peakEquity;
      if(dd >= InpHardMaxEquityDDPct)
      {
         g_hardLocked = true;
         CloseOwnPosition("hard DD lock");
      }
   }

   if(g_monthStartEquity > 0.0)
   {
      double monthRet = 100.0 * (eq - g_monthStartEquity) / g_monthStartEquity;
      if(monthRet >= InpMonthlyProfitLockPct || monthRet <= -InpMonthlyLossLockPct)
      {
         g_monthLocked = true;
         CloseOwnPosition("monthly lock");
      }
   }
}

bool IsNewSignalBar()
{
   datetime t = iTime(_Symbol, InpSignalTF, 0);
   if(t <= 0) return false;
   if(t == g_lastBarTime) return false;
   g_lastBarTime = t;
   return true;
}

bool EntrySpacingOK()
{
   if(g_lastEntryBarTime <= 0) return true;
   int shift = iBarShift(_Symbol, InpSignalTF, g_lastEntryBarTime, true);
   if(shift < 0) return true;
   return (shift >= InpMinBarsBetweenEntries);
}

bool GetIndicators(double &fast1, double &slow1, double &adx1,
                   double &plus1, double &minus1, double &atr1)
{
   double fast[], slow[], adx[], plusdi[], minusdi[], atr[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);
   ArraySetAsSeries(adx, true);
   ArraySetAsSeries(plusdi, true);
   ArraySetAsSeries(minusdi, true);
   ArraySetAsSeries(atr, true);

   if(CopyBuffer(hFast, 0, 0, 3, fast) < 3) return false;
   if(CopyBuffer(hSlow, 0, 0, 3, slow) < 3) return false;
   if(CopyBuffer(hADX,  0, 0, 3, adx) < 3) return false;
   if(CopyBuffer(hADX,  1, 0, 3, plusdi) < 3) return false;
   if(CopyBuffer(hADX,  2, 0, 3, minusdi) < 3) return false;
   if(CopyBuffer(hATR,  0, 0, 3, atr) < 3) return false;

   fast1  = fast[1];
   slow1  = slow[1];
   adx1   = adx[1];
   plus1  = plusdi[1];
   minus1 = minusdi[1];
   atr1   = atr[1];
   return (atr1 > 0.0);
}

bool GetBreakoutLevels(double &highest, double &lowest)
{
   int n = MathMax(5, InpBreakoutLookback);
   double highs[], lows[];
   ArrayResize(highs, n);
   ArrayResize(lows, n);
   ArraySetAsSeries(highs, true);
   ArraySetAsSeries(lows, true);

   if(CopyHigh(_Symbol, InpSignalTF, 2, n, highs) < n) return false;
   if(CopyLow(_Symbol,  InpSignalTF, 2, n, lows) < n) return false;

   highest = highs[0];
   lowest  = lows[0];
   for(int i=1; i<n; i++)
   {
      if(highs[i] > highest) highest = highs[i];
      if(lows[i]  < lowest)  lowest  = lows[i];
   }
   return true;
}

double CalculateVolume(ENUM_ORDER_TYPE type, double entry, double stop)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity <= 0.0) return 0.0;

   double riskMoney = equity * InpRiskPct / 100.0;
   if(riskMoney <= 0.0) return 0.0;

   double profitOneLot = 0.0;
   if(!OrderCalcProfit(type, _Symbol, 1.0, entry, stop, profitOneLot))
      return 0.0;

   double lossOneLot = MathAbs(profitOneLot);
   if(lossOneLot <= 0.0) return 0.0;

   double lots = riskMoney / lossOneLot;

   // Margin-use cap. This is a risk proxy; it is NOT a literal guarantee of leverage-free CFD exposure.
   double marginOneLot = 0.0;
   if(InpMaxMarginUsePct > 0.0 &&
      OrderCalcMargin(type, _Symbol, 1.0, entry, marginOneLot) &&
      marginOneLot > 0.0)
   {
      double maxMarginMoney = equity * InpMaxMarginUsePct / 100.0;
      double maxLotsByMargin = maxMarginMoney / marginOneLot;
      lots = MathMin(lots, maxLotsByMargin);
   }

   return ClampVolume(lots);
}

void ManageTrailingStop()
{
   if(!HasOwnPosition()) return;

   double atrBuf[];
   ArraySetAsSeries(atrBuf, true);
   if(CopyBuffer(hATR, 0, 0, 2, atrBuf) < 2) return;
   double atr = atrBuf[1];
   if(atr <= 0.0) return;

   long   ptype   = PositionGetInteger(POSITION_TYPE);
   double open    = PositionGetDouble(POSITION_PRICE_OPEN);
   double oldSL   = PositionGetDouble(POSITION_SL);
   double oldTP   = PositionGetDouble(POSITION_TP);
   double bid     = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask     = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   if(ptype == POSITION_TYPE_BUY)
   {
      if(bid - open < InpTrailStartATR * atr) return;
      double newSL = NormalizeDouble(bid - InpTrailATR * atr, digits);
      if((oldSL <= 0.0 || newSL > oldSL) && newSL < bid)
         trade.PositionModify(_Symbol, newSL, oldTP);
   }
   else if(ptype == POSITION_TYPE_SELL)
   {
      if(open - ask < InpTrailStartATR * atr) return;
      double newSL = NormalizeDouble(ask + InpTrailATR * atr, digits);
      if((oldSL <= 0.0 || newSL < oldSL) && newSL > ask)
         trade.PositionModify(_Symbol, newSL, oldTP);
   }
}

void EvaluateEntry()
{
   if(g_hardLocked || g_monthLocked) return;
   if(HasOwnPosition()) return;
   if(!EntrySpacingOK()) return;

   MqlRates bars[];
   ArraySetAsSeries(bars, true);
   if(CopyRates(_Symbol, InpSignalTF, 0, 3, bars) < 3) return;

   double fast1, slow1, adx1, plus1, minus1, atr1;
   if(!GetIndicators(fast1, slow1, adx1, plus1, minus1, atr1)) return;

   double highest, lowest;
   if(!GetBreakoutLevels(highest, lowest)) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid <= 0.0 || ask <= 0.0) return;

   double spread = ask - bid;
   if(spread > atr1 * InpMaxSpreadATRFrac) return;

   double close1 = bars[1].close;
   bool longSignal = (fast1 > slow1 && close1 > fast1 && adx1 >= InpMinADX && plus1 > minus1 && close1 > highest);
   bool shortSignal = (fast1 < slow1 && close1 < fast1 && adx1 >= InpMinADX && minus1 > plus1 && close1 < lowest);

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   bool ok = false;

   if(longSignal)
   {
      double entry = ask;
      double sl = NormalizeDouble(entry - InpSL_ATR * atr1, digits);
      double tp = NormalizeDouble(entry + (entry - sl) * InpRewardRisk, digits);
      double vol = CalculateVolume(ORDER_TYPE_BUY, entry, sl);
      if(vol > 0.0)
         ok = trade.PositionOpen(_Symbol, ORDER_TYPE_BUY, vol, entry, sl, tp, "IGEA-long");
   }
   else if(shortSignal)
   {
      double entry = bid;
      double sl = NormalizeDouble(entry + InpSL_ATR * atr1, digits);
      double tp = NormalizeDouble(entry - (sl - entry) * InpRewardRisk, digits);
      double vol = CalculateVolume(ORDER_TYPE_SELL, entry, sl);
      if(vol > 0.0)
         ok = trade.PositionOpen(_Symbol, ORDER_TYPE_SELL, vol, entry, sl, tp, "IGEA-short");
   }

   if(ok)
   {
      if(trade.ResultRetcode() == TRADE_RETCODE_DONE || trade.ResultRetcode() == TRADE_RETCODE_PLACED || trade.ResultDeal() > 0)
         g_lastEntryBarTime = g_lastBarTime;
      else
         Print("Open request not executed retcode=", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
   }
}

// --------------------------- Lifecycle -------------------------------
int OnInit()
{
   // Hard safety gate: this project is for MT5 Strategy Tester/optimization only.
   // It refuses to initialize on a live chart.
   if(!MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_OPTIMIZATION))
   {
      Print("IndustrialGradeEA_BacktestOnly: live execution is disabled by design.");
      return INIT_FAILED;
   }

   if(InpFastEMA < 2 || InpSlowEMA <= InpFastEMA || InpATRPeriod < 2 || InpADXPeriod < 2)
      return INIT_PARAMETERS_INCORRECT;
   if(InpRiskPct <= 0.0 || InpRiskPct > 2.0)
      return INIT_PARAMETERS_INCORRECT;
   if(InpHardMaxEquityDDPct <= 0.0 || InpHardMaxEquityDDPct > 30.0)
      return INIT_PARAMETERS_INCORRECT;

   hFast = iMA(_Symbol, InpSignalTF, InpFastEMA, 0, MODE_EMA, PRICE_CLOSE);
   hSlow = iMA(_Symbol, InpSignalTF, InpSlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   hADX  = iADX(_Symbol, InpSignalTF, InpADXPeriod);
   hATR  = iATR(_Symbol, InpSignalTF, InpATRPeriod);

   if(hFast == INVALID_HANDLE || hSlow == INVALID_HANDLE || hADX == INVALID_HANDLE || hATR == INVALID_HANDLE)
      return INIT_FAILED;

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviationPoints);
   trade.SetAsyncMode(false);
   trade.SetTypeFillingBySymbol(_Symbol);

   g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   g_monthStartEquity = g_peakEquity;
   g_monthKey = MonthKey(TimeCurrent());
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(hFast != INVALID_HANDLE) IndicatorRelease(hFast);
   if(hSlow != INVALID_HANDLE) IndicatorRelease(hSlow);
   if(hADX  != INVALID_HANDLE) IndicatorRelease(hADX);
   if(hATR  != INVALID_HANDLE) IndicatorRelease(hATR);
}

void OnTick()
{
   UpdateRiskLocks();
   if(g_hardLocked) return;

   // Trailing can react to ticks, but entries are evaluated only once per signal bar.
   ManageTrailingStop();

   if(!IsNewSignalBar()) return;
   EvaluateEntry();
}

// Custom optimization score: rewards risk-adjusted performance and rejects bad DD / too-few-trade runs.
double OnTester()
{
   double dd       = TesterStatistics(STAT_EQUITY_DDREL_PERCENT);
   double pf       = TesterStatistics(STAT_PROFIT_FACTOR);
   double sharpe   = TesterStatistics(STAT_SHARPE_RATIO);
   double recovery = TesterStatistics(STAT_RECOVERY_FACTOR);
   double profit   = TesterStatistics(STAT_PROFIT);
   double initial  = TesterStatistics(STAT_INITIAL_DEPOSIT);
   double trades   = TesterStatistics(STAT_TRADES);

   if(dd > InpHardMaxEquityDDPct || trades < InpMinTradesForTesterScore || initial <= 0.0)
      return -1000000.0 - dd;

   if(!MathIsValidNumber(pf) || pf > 10.0) pf = 10.0;
   if(!MathIsValidNumber(sharpe)) sharpe = -5.0;
   if(!MathIsValidNumber(recovery)) recovery = -5.0;

   double retPct = 100.0 * profit / initial;
   double score = retPct + 20.0 * sharpe + 8.0 * pf + 5.0 * recovery - 2.0 * dd;
   return score;
}
